import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

/// Values from GoogleService-Info.plist and google-services.json. These identify
/// the project and aren't secrets; access is enforced by firebase/firestore.rules.
class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform => switch (defaultTargetPlatform) {
        TargetPlatform.iOS => ios,
        TargetPlatform.android => android,
        _ => throw UnsupportedError('Firebase is not configured for this platform'),
      };

  static const ios = FirebaseOptions(
    apiKey: 'AIzaSyDludb96n1ieY1p3XRcbSKxlTzZNl6fRuQ',
    appId: '1:718364120617:ios:2d8b392dc524c2df75ee38',
    messagingSenderId: '718364120617',
    projectId: 'custom-watch-500422-u2',
    storageBucket: 'custom-watch-500422-u2.firebasestorage.app',
    iosBundleId: 'com.albertazzilabs.progress',
  );

  static const android = FirebaseOptions(
    apiKey: 'AIzaSyCLGI2ivPvR8HBjreDGAdhjb6E6GtlPMIs',
    appId: '1:718364120617:android:39a1c8defe9eadda75ee38',
    messagingSenderId: '718364120617',
    projectId: 'custom-watch-500422-u2',
    storageBucket: 'custom-watch-500422-u2.firebasestorage.app',
  );
}
