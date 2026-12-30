const assert = require('node:assert/strict');
const { test, after } = require('node:test');
const { initializeApp, deleteApp } = require('firebase/app');
const {
  connectAuthEmulator, createUserWithEmailAndPassword, getAuth, signInWithEmailAndPassword,
} = require('firebase/auth');
const {
  collection, connectFirestoreEmulator, doc, getDocs, getFirestore, setDoc, terminate,
} = require('firebase/firestore');
const { connectFunctionsEmulator, getFunctions, httpsCallable } = require('firebase/functions');

const apps = [];
function client(name) {
  const app = initializeApp({ projectId: 'demo-progress', apiKey: 'fake' }, name);
  const auth = getAuth(app);
  connectAuthEmulator(auth, 'http://127.0.0.1:9099', { disableWarnings: true });
  const db = getFirestore(app);
  connectFirestoreEmulator(db, '127.0.0.1', 8080);
  const fns = getFunctions(app, 'us-west2');
  connectFunctionsEmulator(fns, '127.0.0.1', 5001);
  apps.push({ app, db });
  return { auth, db, deleteAccount: httpsCallable(fns, 'deleteAccount') };
}
after(async () => {
  for (const { app, db } of apps) { await terminate(db); await deleteApp(app); }
});

async function signUpWithData(c, email) {
  const { user } = await createUserWithEmailAndPassword(c.auth, email, 'password');
  await setDoc(doc(c.db, `users/${user.uid}/groups/g1`), { name: 'Push' });
  await setDoc(doc(c.db, `users/${user.uid}/exercises/e1`), {
    name: 'Bench', logs: { l1: { date: '2026-01-01', weight: 100 } },
  });
  return user.uid;
}

// Bypasses rules, so an empty result means deleted rather than denied.
async function adminDocs(path) {
  const res = await fetch(
    `http://127.0.0.1:8080/v1/projects/demo-progress/databases/(default)/documents/${path}`,
    { headers: { Authorization: 'Bearer owner' } },
  );
  assert.equal(res.status, 200);
  return (await res.json()).documents ?? [];
}

test('signed-out callers are rejected', async () => {
  await assert.rejects(client('anon').deleteAccount(), { code: 'functions/unauthenticated' });
});

test("deletes only the caller's data and login", async () => {
  const stamp = Date.now();
  const alice = client('alice');
  const bob = client('bob');
  const aliceUid = await signUpWithData(alice, `alice${stamp}@example.com`);
  const bobUid = await signUpWithData(bob, `bob${stamp}@example.com`);
  assert.equal((await adminDocs(`users/${aliceUid}/exercises`)).length, 1);

  // A uid in the payload must be ignored.
  assert.deepEqual((await alice.deleteAccount({ uid: bobUid })).data, { deleted: true });

  assert.equal((await adminDocs(`users/${aliceUid}/exercises`)).length, 0);
  assert.equal((await adminDocs(`users/${aliceUid}/groups`)).length, 0);
  await assert.rejects(
    signInWithEmailAndPassword(client('again').auth, `alice${stamp}@example.com`, 'password'),
    (e) => /user-not-found|invalid-credential/.test(e.code),
  );

  assert.equal((await getDocs(collection(bob.db, `users/${bobUid}/exercises`))).size, 1);
  assert.equal((await getDocs(collection(bob.db, `users/${bobUid}/groups`))).size, 1);
  await signInWithEmailAndPassword(client('bob2').auth, `bob${stamp}@example.com`, 'password');
});
