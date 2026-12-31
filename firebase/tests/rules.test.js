const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test, before, after, beforeEach } = require('node:test');
const {
  initializeTestEnvironment, assertFails, assertSucceeds,
} = require('@firebase/rules-unit-testing');
const {
  collection, deleteDoc, doc, getDoc, getDocs, setDoc, updateDoc,
} = require('firebase/firestore');

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-progress-rules',
    firestore: { rules: readFileSync(join(__dirname, '../firestore.rules'), 'utf8') },
  });
});
after(() => env.cleanup());
beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users/alice/exercises/e1'), { name: 'Bench', logs: {} });
    await setDoc(doc(ctx.firestore(), 'users/alice/groups/g1'), { name: 'Push' });
  });
});

for (const kind of ['exercises', 'groups']) {
  test(`owner can list, create, update and delete ${kind}`, async () => {
    const db = env.authenticatedContext('alice').firestore();
    await assertSucceeds(getDocs(collection(db, `users/alice/${kind}`)));
    await assertSucceeds(setDoc(doc(db, `users/alice/${kind}/new`), { name: 'x' }));
    await assertSucceeds(updateDoc(doc(db, `users/alice/${kind}/new`), { name: 'y' }));
    await assertSucceeds(deleteDoc(doc(db, `users/alice/${kind}/new`)));
  });

  for (const who of ['another user', 'a signed-out client']) {
    test(`${who} cannot touch ${kind}`, async () => {
      const ctx = who === 'another user'
        ? env.authenticatedContext('bob') : env.unauthenticatedContext();
      const db = ctx.firestore();
      const id = kind === 'exercises' ? 'e1' : 'g1';
      await assertFails(getDocs(collection(db, `users/alice/${kind}`)));
      await assertFails(getDoc(doc(db, `users/alice/${kind}/${id}`)));
      await assertFails(setDoc(doc(db, `users/alice/${kind}/new`), { name: 'x' }));
      await assertFails(updateDoc(doc(db, `users/alice/${kind}/${id}`), { name: 'x' }));
      await assertFails(deleteDoc(doc(db, `users/alice/${kind}/${id}`)));
    });
  }
}

test('paths outside the two collections are denied, even to the owner', async () => {
  const db = env.authenticatedContext('alice').firestore();
  await assertFails(setDoc(doc(db, 'users/alice'), { a: 1 }));
  await assertFails(setDoc(doc(db, 'users/alice/other/x'), { a: 1 }));
  await assertFails(getDocs(collection(db, 'users')));
  await assertFails(setDoc(doc(db, 'anything/x'), { a: 1 }));
});
