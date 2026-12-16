import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import 'auth_api.dart';
import 'auth_config.dart';

/// The user closed the Apple or Google window: not an error.
class SignInCancelled implements Exception {}

/// Native "Sign in with Apple" and "Sign in with Google" windows; the token
/// they give is then exchanged for a Supabase session.
class SocialSignIn {
  SocialSignIn(this.api);

  final AuthApi api;
  bool _googleReady = false;

  /// Apple sign-in is offered on iPhone only (App Store requires it there
  /// when Google sign-in is offered).
  bool get appleAvailable => Platform.isIOS;

  bool get googleAvailable => kGoogleWebClientId.isNotEmpty && (!Platform.isIOS || kGoogleIosClientId.isNotEmpty);

  Future<AuthSession> apple() async {
    final rawNonce = randomNonce();
    final AuthorizationCredentialAppleID credential;
    try {
      credential = await SignInWithApple.getAppleIDCredential(
        scopes: [AppleIDAuthorizationScopes.email, AppleIDAuthorizationScopes.fullName],
        nonce: sha256.convert(utf8.encode(rawNonce)).toString(),
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) throw SignInCancelled();
      if (e.code == AuthorizationErrorCode.unknown) {
        // Error 1000: the app has no "Sign in with Apple" capability yet
        // (needs the paid Apple Developer account).
        throw AuthException(
          'Вход через Apple заработает в сборке с платным аккаунтом разработчика Apple. '
          'Пока войди по email.',
        );
      }
      throw AuthException('Apple не дал войти: ${e.message}');
    }
    final idToken = credential.identityToken;
    if (idToken == null) throw AuthException('Apple не вернул данные для входа');
    final session = await api.signInWithIdToken(provider: 'apple', idToken: idToken, nonce: rawNonce);
    // Apple gives the name only on the very first sign-in: keep it.
    final name = [
      credential.givenName,
      credential.familyName,
    ].whereType<String>().where((s) => s.trim().isNotEmpty).join(' ');
    if (name.isNotEmpty && (session.name == null || session.name!.isEmpty)) {
      try {
        await api.updateName(session.accessToken, name);
      } on Object {
        // Not important: the user can type a name later.
      }
      return session.copyWith(name: name);
    }
    return session;
  }

  Future<AuthSession> google() async {
    final g = GoogleSignIn.instance;
    if (!_googleReady) {
      await g.initialize(clientId: Platform.isIOS ? kGoogleIosClientId : null, serverClientId: kGoogleWebClientId);
      _googleReady = true;
    }
    final GoogleSignInAccount account;
    try {
      account = await g.authenticate(scopeHint: const ['email', 'profile']);
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) throw SignInCancelled();
      throw AuthException('Google не дал войти: ${e.description ?? e.code.name}');
    }
    final idToken = account.authentication.idToken;
    if (idToken == null) throw AuthException('Google не вернул данные для входа');
    return api.signInWithIdToken(provider: 'google', idToken: idToken);
  }

  /// Lets the next Google sign-in pick another account.
  Future<void> signOut() async {
    if (_googleReady) {
      try {
        await GoogleSignIn.instance.signOut();
      } on Object {
        // Nothing to do.
      }
    }
  }

  static String randomNonce([int length = 32]) {
    const abc = '0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._';
    final r = Random.secure();
    return List.generate(length, (_) => abc[r.nextInt(abc.length)]).join();
  }
}
