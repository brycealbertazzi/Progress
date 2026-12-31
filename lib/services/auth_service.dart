import 'dart:convert';
import 'dart:math';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import '../config/app_config.dart';

class AuthService {
  static final AuthService instance = AuthService._();
  AuthService._();

  final _auth = FirebaseAuth.instance;

  User? get currentUser => _auth.currentUser;
  Stream<User?> get onAuthStateChange => _auth.authStateChanges();

  String? get avatarUrl {
    final user = _auth.currentUser;
    if (user == null) return null;
    return user.photoURL ??
        user.providerData.map((p) => p.photoURL).nonNulls.firstOrNull;
  }

  Future<void> initialize() async {
    // clientId (iOS) is read from GIDClientID in Info.plist.
    // serverClientId causes the ID token's aud to be the web client ID,
    // which is what Firebase validates against.
    await GoogleSignIn.instance.initialize(
      serverClientId: AppConfig.googleWebClientId,
    );
  }

  Future<void> signInWithGoogle() async {
    try {
      final account = await GoogleSignIn.instance.authenticate();
      final idToken = account.authentication.idToken;
      debugPrint('[Auth] Google authenticate() succeeded. idToken null: ${idToken == null}');
      if (idToken == null) throw Exception('Google sign-in failed: no ID token received');

      await _auth.signInWithCredential(
        GoogleAuthProvider.credential(idToken: idToken),
      );
      debugPrint('[Auth] Firebase signInWithCredential succeeded');
    } on GoogleSignInException catch (e) {
      debugPrint('[Auth] GoogleSignInException: code=${e.code} description=${e.description} details=${e.details}');
      if (e.code == GoogleSignInExceptionCode.canceled) return;
      rethrow;
    } on FirebaseAuthException catch (e, st) {
      debugPrint('[Auth] FirebaseAuthException: code=${e.code} message=${e.message}\n$st');
      rethrow;
    } catch (e, st) {
      debugPrint('[Auth] sign-in error: $e\n$st');
      rethrow;
    }
  }

  Future<void> signOut() async {
    await GoogleSignIn.instance.signOut();
    await _auth.signOut();
  }

  Future<void> signInWithApple() async {
    final rawNonce = _generateNonce();
    final hashedNonce = _sha256of(rawNonce);

    final credential = await SignInWithApple.getAppleIDCredential(
      scopes: [
        AppleIDAuthorizationScopes.email,
        AppleIDAuthorizationScopes.fullName,
      ],
      nonce: hashedNonce,
    );

    final idToken = credential.identityToken;
    if (idToken == null) throw Exception('Apple sign-in failed: no identity token');

    await _auth.signInWithCredential(
      AppleAuthProvider.credentialWithIDToken(
        idToken,
        rawNonce,
        AppleFullPersonName(
          givenName: credential.givenName,
          familyName: credential.familyName,
        ),
      ),
    );
  }

  String _generateNonce([int length = 32]) {
    const charset = '0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._';
    final random = Random.secure();
    return List.generate(length, (_) => charset[random.nextInt(charset.length)]).join();
  }

  String _sha256of(String input) {
    final bytes = utf8.encode(input);
    final digest = sha256.convert(bytes);
    return digest.toString();
  }

  Future<void> deleteAccount() async {
    // Deletes the user's data and login on the server (firebase/functions).
    await FirebaseFunctions.instanceFor(region: 'us-west2')
        .httpsCallable('deleteAccount')
        .call<void>();
    await GoogleSignIn.instance.signOut();
    await _auth.signOut();
  }
}
