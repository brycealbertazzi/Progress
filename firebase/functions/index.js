const { initializeApp } = require('firebase-admin/app');
const { getAuth } = require('firebase-admin/auth');
const { getFirestore } = require('firebase-admin/firestore');
const { onCall, HttpsError } = require('firebase-functions/v2/https');

initializeApp();

// Permanently deletes the caller's workout data and login. Runs server-side
// because the client SDK refuses to delete a user who hasn't signed in recently.
// Data goes first: if a step fails the login still exists, so the user can retry.
exports.deleteAccount = onCall(
  { region: 'us-west2', maxInstances: 5 },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) throw new HttpsError('unauthenticated', 'You must be signed in.');

    const db = getFirestore();
    await db.recursiveDelete(db.doc(`users/${uid}`));

    try {
      await getAuth().deleteUser(uid);
    } catch (e) {
      // Already gone, e.g. a retry after the response was lost.
      if (e.code !== 'auth/user-not-found') throw e;
    }
    return { deleted: true };
  },
);
