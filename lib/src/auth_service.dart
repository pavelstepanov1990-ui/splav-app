import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_api.dart';

/// Keeps the signed-in user on the phone and renews their key when needed.
///
/// The app works fully without an account; signing in adds cloud backup of
/// routes and ties groups to the person instead of to one phone.
class AuthService extends ChangeNotifier {
  AuthService({AuthApi? api}) : api = api ?? AuthApi();

  static const _sessionKey = 'auth_session_v1';

  final AuthApi api;
  AuthSession? _session;
  Future<AuthSession?>? _refreshing;

  AuthSession? get session => _session;
  bool get signedIn => _session != null;
  bool get isConfigured => api.isConfigured;

  /// Loads the saved session. Works with no network.
  Future<void> restore() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_sessionKey);
    if (raw == null) return;
    try {
      _session = AuthSession.fromAuthResponse(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      await prefs.remove(_sessionKey);
    }
    notifyListeners();
  }

  /// Saves a session got from any way of signing in.
  Future<void> signedInWith(AuthSession s) async {
    _session = s;
    await _save();
    notifyListeners();
  }

  /// A fresh access key for server calls, or null when not signed in.
  /// With no network it returns the old key; the call then fails as offline.
  Future<String?> accessToken() async {
    final s = _session;
    if (s == null) return null;
    if (!s.needsRefresh()) return s.accessToken;
    final renewed = await (_refreshing ??= _refresh(s).whenComplete(() => _refreshing = null));
    return renewed?.accessToken;
  }

  Future<AuthSession?> _refresh(AuthSession s) async {
    try {
      final fresh = await api.refresh(s.refreshToken);
      // Keep a name set on this phone if the server has none yet.
      _session = fresh.name == null && s.name != null ? fresh.copyWith(name: s.name) : fresh;
      await _save();
      notifyListeners();
      return _session;
    } on AuthException catch (e) {
      if (e.offline) return s;
      // The server no longer accepts this sign-in (signed out elsewhere,
      // account deleted): forget it.
      await _forget();
      return null;
    }
  }

  Future<void> updateName(String name) async {
    final token = await accessToken();
    if (token == null) return;
    await api.updateName(token, name);
    _session = _session?.copyWith(name: name.trim());
    await _save();
    notifyListeners();
  }

  /// Signs out on this phone. Routes and the map stay on the phone.
  Future<void> signOut() async {
    final s = _session;
    await _forget();
    if (s != null) {
      unawaited(api.signOut(s.accessToken).catchError((Object _) {}));
    }
  }

  Future<void> deleteAccount() async {
    final token = await accessToken();
    if (token == null) return;
    await api.deleteAccount(token);
    await _forget();
  }

  Future<void> _forget() async {
    _session = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_sessionKey);
    notifyListeners();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final s = _session;
    if (s == null) {
      await prefs.remove(_sessionKey);
    } else {
      await prefs.setString(_sessionKey, jsonEncode(s.toJson()));
    }
  }
}
