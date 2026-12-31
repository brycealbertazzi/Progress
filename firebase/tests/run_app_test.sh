#!/bin/sh
# Usage: firebase/tests/run_app_test.sh <simulator or device id>
cd "$(dirname "$0")/.." || exit 1
exec firebase emulators:exec --project demo-progress --only auth,firestore,functions \
  "cd .. && flutter test integration_test/firebase_test.dart -d $1"
