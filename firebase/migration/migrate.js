// One-time copy of Supabase logins and workout data into Firebase.
//
//   node migration/migrate.js --dir <export folder> --project <id> [--write] [--overwrite]
//
// The folder holds data.sql and auth.sql from `supabase db dump --use-copy`.
// Without --write nothing is changed. Existing Firestore documents that differ
// from the export stop the run unless --overwrite is given.
const { readFileSync } = require('node:fs');
const { createRequire } = require('node:module');
const { join } = require('node:path');
const { isDeepStrictEqual, parseArgs } = require('node:util');

const req = createRequire(join(__dirname, '../functions/package.json'));
const { initializeApp } = req('firebase-admin/app');
const { getAuth } = req('firebase-admin/auth');
const { getFirestore, Timestamp } = req('firebase-admin/firestore');

const { values: args } = parseArgs({
  options: {
    dir: { type: 'string' },
    project: { type: 'string' },
    write: { type: 'boolean', default: false },
    overwrite: { type: 'boolean', default: false },
  },
});
if (!args.dir || !args.project) throw new Error('--dir and --project are required');

const ESCAPES = { b: '\b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v' };
function field(raw) {
  if (raw === '\\N') return null;
  return raw.replace(/\\(.)/g, (_, c) => ESCAPES[c] ?? c);
}

function readTables(file) {
  const tables = {};
  let current = null;
  for (const line of readFileSync(join(args.dir, file), 'utf8').split('\n')) {
    const header = line.match(/^COPY "(\w+)"\."(\w+)" \((.*)\) FROM stdin;$/);
    if (header) {
      current = { cols: [...header[3].matchAll(/"(\w+)"/g)].map((m) => m[1]), rows: [] };
      tables[`${header[1]}.${header[2]}`] = current.rows;
    } else if (line === '\\.') {
      current = null;
    } else if (current) {
      const cells = line.split('\t');
      if (cells.length !== current.cols.length) throw new Error(`Malformed row in ${file}`);
      current.rows.push(Object.fromEntries(current.cols.map((c, i) => [c, field(cells[i])])));
    }
  }
  return tables;
}

const int = (v) => (v === null ? null : Number.parseInt(v, 10));
function millis(v) {
  const ms = Date.parse(v.replace(' ', 'T').replace(/([+-]\d\d)$/, '$1:00'));
  if (Number.isNaN(ms)) throw new Error(`Bad timestamp ${v}`);
  return ms;
}
function timestamp(v) {
  if (v === null) return null;
  const micros = (v.match(/\.(\d+)/)?.[1] ?? '').padEnd(6, '0');
  return new Timestamp(Math.floor(millis(v) / 1000), Number(micros) * 1000);
}

function buildDocs(data, uidFor) {
  const docs = new Map();
  for (const g of data['public.exercise_groups']) {
    docs.set(`users/${uidFor(g.user_id)}/groups/${g.id}`, {
      name: g.name,
      parent_group_id: g.parent_group_id,
      order_index: int(g.order_index),
    });
  }
  const logsOf = new Map(data['public.exercises'].map((e) => [e.id, {}]));
  const ownerOf = new Map(data['public.exercises'].map((e) => [e.id, e.user_id]));
  for (const l of data['public.workout_logs']) {
    if (ownerOf.get(l.exercise_id) !== l.user_id) throw new Error(`Log ${l.id} has a mismatched owner`);
    logsOf.get(l.exercise_id)[l.id] = {
      date: l.date,
      weight: Number(l.weight),
      total_reps: int(l.total_reps),
      total_time: int(l.total_time),
      is_hours_used: l.is_hours_used === 't',
      created_at: timestamp(l.created_at),
    };
  }
  for (const e of data['public.exercises']) {
    docs.set(`users/${uidFor(e.user_id)}/exercises/${e.id}`, {
      name: e.name,
      exercise_type: e.exercise_type,
      is_bodyweight_only: e.is_bodyweight_only === 't',
      order_index: int(e.order_index),
      group_id: e.group_id,
      created_at: timestamp(e.created_at),
      logs: logsOf.get(e.id),
    });
  }
  return docs;
}

const key = (provider, sub) => `${provider}|${sub}`;
const firebaseProvider = { google: 'google.com', apple: 'apple.com' };
const defined = (o) => Object.fromEntries(Object.entries(o).filter(([, v]) => v != null));

async function listUsers(auth) {
  const users = [];
  let page;
  do {
    page = await auth.listUsers(1000, page?.pageToken);
    users.push(...page.users);
  } while (page.pageToken);
  return users;
}

function planUsers(tables, existing) {
  const byIdentity = new Map(
    existing.flatMap((u) => u.providerData.map((p) => [key(p.providerId, p.uid), u.uid])));
  const byEmail = new Map(existing.filter((u) => u.email).map((u) => [u.email.toLowerCase(), u.uid]));
  const uidMap = new Map();
  const toImport = [];
  for (const u of tables['auth.users']) {
    const identities = tables['auth.identities'].filter((i) => i.user_id === u.id);
    const providerData = identities.map((i) => {
      const providerId = firebaseProvider[i.provider];
      if (!providerId) throw new Error(`Unsupported provider ${i.provider}`);
      const d = JSON.parse(i.identity_data);
      return defined({
        providerId,
        uid: i.provider_id,
        email: d.email,
        displayName: d.full_name ?? d.name,
        photoURL: d.avatar_url ?? d.picture,
      });
    });
    if (!providerData.length) throw new Error(`User ${u.id} has no way to sign in`);

    const matches = new Set(
      providerData.map((p) => byIdentity.get(key(p.providerId, p.uid))).filter(Boolean));
    if (matches.size > 1) throw new Error(`User ${u.id} matches several Firebase logins`);
    if (matches.size === 1) {
      uidMap.set(u.id, [...matches][0]);
      continue;
    }
    if (u.email && byEmail.has(u.email.toLowerCase())) {
      throw new Error(`User ${u.id}: email is taken by a Firebase login with another provider`);
    }
    uidMap.set(u.id, u.id);
    toImport.push(defined({
      uid: u.id,
      email: u.email,
      emailVerified: u.email_confirmed_at !== null,
      displayName: providerData.find((p) => p.displayName)?.displayName,
      photoURL: providerData.find((p) => p.photoURL)?.photoURL,
      metadata: defined({
        creationTime: new Date(millis(u.created_at)).toUTCString(),
        lastSignInTime: u.last_sign_in_at && new Date(millis(u.last_sign_in_at)).toUTCString(),
      }),
      providerData,
    }));
  }
  return { uidMap, toImport };
}

async function main() {
  const tables = { ...readTables('data.sql'), ...readTables('auth.sql') };
  initializeApp({ projectId: args.project });
  const auth = getAuth();
  const db = getFirestore();
  const getAll = async (docs) => {
    const paths = [...docs.keys()];
    return paths.length ? db.getAll(...paths.map((p) => db.doc(p))) : [];
  };

  const { uidMap, toImport } = planUsers(tables, await listUsers(auth));
  const docs = buildDocs(tables, (id) => {
    if (!uidMap.has(id)) throw new Error(`Row belongs to unknown user ${id}`);
    return uidMap.get(id);
  });

  const count = (t) => tables[t].length;
  console.log(`Project   ${args.project}${process.env.FIRESTORE_EMULATOR_HOST ? ' (local emulator)' : ''}`);
  console.log(`Logins    ${count('auth.users')}: ${toImport.length} to import, ${uidMap.size - toImport.length} already in Firebase`);
  console.log(`Groups    ${count('public.exercise_groups')}`);
  console.log(`Exercises ${count('public.exercises')}`);
  console.log(`Logs      ${count('public.workout_logs')}`);

  const pending = new Map();
  let same = 0;
  let different = 0;
  for (const snap of await getAll(docs)) {
    const want = docs.get(snap.ref.path);
    if (snap.exists && isDeepStrictEqual(snap.data(), want)) same++;
    else {
      if (snap.exists) different++;
      pending.set(snap.ref.path, want);
    }
  }
  console.log(`Documents ${docs.size}: ${same} already copied, ${pending.size - different} new, ${different} changed in Firebase`);
  let extra = 0;
  for (const uid of new Set(uidMap.values())) {
    for (const kind of ['groups', 'exercises']) {
      for (const ref of await db.collection(`users/${uid}/${kind}`).listDocuments()) {
        if (!docs.has(ref.path)) extra++;
      }
    }
  }
  console.log(`Made in the new app: ${extra} (left alone)`);

  if (different && !args.overwrite) {
    throw new Error('Some documents were changed in Firebase since the last copy; nothing written.');
  }
  if (!args.write) return console.log('\nDry run: nothing was written.');

  if (toImport.length) {
    const result = await auth.importUsers(toImport);
    if (result.failureCount) {
      throw new Error(`Login import failed, no workouts copied: ${result.errors.map((e) => `#${e.index} ${e.error.message}`).join('; ')}`);
    }
  }
  const entries = [...pending];
  for (let i = 0; i < entries.length; i += 200) {
    const batch = db.batch();
    for (const [path, doc] of entries.slice(i, i + 200)) batch.set(db.doc(path), doc);
    await batch.commit();
  }

  // Read everything back and compare every field with the export.
  let logs = 0;
  for (const snap of await getAll(docs)) {
    if (!isDeepStrictEqual(snap.data(), docs.get(snap.ref.path))) throw new Error(`Mismatch at ${snap.ref.path}`);
    logs += Object.keys(snap.data().logs ?? {}).length;
  }
  const after = planUsers(tables, await listUsers(auth));
  if (after.toImport.length) throw new Error(`${after.toImport.length} logins are missing after import`);
  console.log(`\nVerified: ${uidMap.size} logins, ${docs.size} documents and ${logs} logs match the export.`);
}

main().catch((e) => {
  console.error(`\nFAILED: ${e.message}`);
  process.exitCode = 1;
});
