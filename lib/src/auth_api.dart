import 'dart:convert';

import 'package:http/http.dart' as http;

import 'group_config.dart';

/// A signed-in user, as Supabase Auth returned them.
class AuthSession {
  const AuthSession({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.userId,
    this.email,
    this.name,
    this.provider,
  });

  /// Short-lived key (about an hour) sent with every call to the server.
  final String accessToken;

  /// Long-lived key used to get a new [accessToken].
  final String refreshToken;
  final DateTime expiresAt;
  final String userId;
  final String? email;

  /// The name other people see in groups.
  final String? name;

  /// email, apple or google.
  final String? provider;

  /// True when the access token is about to run out and should be renewed.
  bool needsRefresh({DateTime? now}) => (now ?? DateTime.now()).isAfter(expiresAt.subtract(const Duration(minutes: 2)));

  /// What to show in the account screen.
  String get label {
    if (name != null && name!.trim().isNotEmpty) return name!;
    if (email != null && email!.isNotEmpty) return email!;
    return 'Аккаунт';
  }

  AuthSession copyWith({String? name}) => AuthSession(
    accessToken: accessToken,
    refreshToken: refreshToken,
    expiresAt: expiresAt,
    userId: userId,
    email: email,
    name: name ?? this.name,
    provider: provider,
  );

  /// Reads Supabase's answer to sign-in, sign-up and refresh.
  factory AuthSession.fromAuthResponse(Map<String, dynamic> j, {DateTime? now}) {
    final user = j['user'] as Map<String, dynamic>? ?? const {};
    final meta = user['user_metadata'] as Map<String, dynamic>? ?? const {};
    final app = user['app_metadata'] as Map<String, dynamic>? ?? const {};
    final expiresAt = j['expires_at'] is num
        ? DateTime.fromMillisecondsSinceEpoch((j['expires_at'] as num).toInt() * 1000)
        : (now ?? DateTime.now()).add(Duration(seconds: (j['expires_in'] as num?)?.toInt() ?? 3600));
    return AuthSession(
      accessToken: j['access_token'] as String,
      refreshToken: j['refresh_token'] as String,
      expiresAt: expiresAt,
      userId: user['id'] as String,
      email: user['email'] as String?,
      name: (meta['name'] ?? meta['full_name']) as String?,
      provider: app['provider'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'expires_at': expiresAt.millisecondsSinceEpoch ~/ 1000,
    'user': {
      'id': userId,
      'email': email,
      'user_metadata': {'name': name},
      'app_metadata': {'provider': provider},
    },
  };
}

/// What happened after "create account" with email.
sealed class SignUpResult {
  const SignUpResult();
}

/// The account is ready and the user is signed in.
class SignedUp extends SignUpResult {
  const SignedUp(this.session);
  final AuthSession session;
}

/// Supabase sent a confirmation letter; the user signs in after clicking it.
class ConfirmEmail extends SignUpResult {
  const ConfirmEmail();
}

/// Talks to Supabase Auth over plain HTTPS (no extra native packages).
///
/// Docs: https://supabase.com/docs/reference/api (GoTrue endpoints under /auth/v1).
class AuthApi {
  AuthApi({http.Client? client, String? url, String? key})
    : _client = client ?? http.Client(),
      _url = url ?? kSupabaseUrl,
      _key = key ?? kSupabaseKey;

  final http.Client _client;
  final String _url;
  final String _key;

  bool get isConfigured => _url.isNotEmpty && _key.isNotEmpty;

  Future<SignUpResult> signUpWithEmail(String email, String password, {String? name}) async {
    final j = await _post('/auth/v1/signup', {
      'email': email.trim(),
      'password': password,
      if (name != null && name.trim().isNotEmpty) 'data': {'name': name.trim()},
    });
    if (j['access_token'] is String) return SignedUp(AuthSession.fromAuthResponse(j));
    return const ConfirmEmail();
  }

  Future<AuthSession> signInWithEmail(String email, String password) async {
    final j = await _post('/auth/v1/token?grant_type=password', {'email': email.trim(), 'password': password});
    return AuthSession.fromAuthResponse(j);
  }

  /// Sign in with an ID token from Apple or Google, got on the phone.
  /// [nonce] is the raw (not hashed) nonce, when one was used.
  Future<AuthSession> signInWithIdToken({
    required String provider,
    required String idToken,
    String? nonce,
    String? accessToken,
  }) async {
    final j = await _post('/auth/v1/token?grant_type=id_token', {
      'provider': provider,
      'id_token': idToken,
      'nonce': ?nonce,
      'access_token': ?accessToken,
    });
    return AuthSession.fromAuthResponse(j);
  }

  Future<AuthSession> refresh(String refreshToken) async {
    final j = await _post('/auth/v1/token?grant_type=refresh_token', {'refresh_token': refreshToken});
    return AuthSession.fromAuthResponse(j);
  }

  /// Sends a letter with a link to set a new password.
  Future<void> sendPasswordReset(String email) async {
    await _post('/auth/v1/recover', {'email': email.trim()});
  }

  /// Saves the name others see in groups.
  Future<void> updateName(String accessToken, String name) async {
    await _send('PUT', '/auth/v1/user', {
      'data': {'name': name.trim()},
    }, accessToken: accessToken);
  }

  Future<void> signOut(String accessToken) async {
    await _send('POST', '/auth/v1/logout', const {}, accessToken: accessToken);
  }

  /// Deletes the account and everything stored for it on the server
  /// (required by the App Store). See supabase/auth.sql.
  Future<void> deleteAccount(String accessToken) async {
    await _send('POST', '/rest/v1/rpc/delete_my_account', const {}, accessToken: accessToken);
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    final r = await _send('POST', path, body);
    return r is Map<String, dynamic> ? r : const {};
  }

  Future<Object?> _send(String method, String path, Map<String, dynamic> body, {String? accessToken}) async {
    if (!isConfigured) throw AuthException('Вход ещё не подключён к серверу');
    final request = http.Request(method, Uri.parse('$_url$path'))
      ..headers.addAll({
        'apikey': _key,
        'Content-Type': 'application/json',
        if (accessToken != null) 'Authorization': 'Bearer $accessToken',
      })
      ..body = jsonEncode(body);
    final http.Response response;
    try {
      response = await http.Response.fromStream(await _client.send(request).timeout(const Duration(seconds: 20)));
    } on Object {
      throw AuthException('Нет связи с сервером. Попробуй, когда будет интернет.', offline: true);
    }
    final text = utf8.decode(response.bodyBytes);
    if (response.statusCode >= 300) throw AuthException(explain(text), status: response.statusCode);
    if (text.isEmpty) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }

  /// Turns Supabase's error into a sentence for the user.
  static String explain(String body) {
    final b = body.toLowerCase();
    if (b.contains('invalid login credentials')) return 'Неверный email или пароль';
    if (b.contains('email not confirmed')) {
      return 'Email ещё не подтверждён. Открой письмо от Сплава и нажми ссылку.';
    }
    if (b.contains('user already registered') || b.contains('already been registered')) {
      return 'Такой email уже зарегистрирован. Нажми «Войти».';
    }
    if (b.contains('password should be') || b.contains('weak_password')) {
      return 'Пароль слишком простой: нужно хотя бы 6 символов';
    }
    if (b.contains('unable to validate email') || b.contains('email_address_invalid')) {
      return 'Похоже, в email опечатка';
    }
    if (b.contains('rate limit') || b.contains('over_email_send_rate_limit')) {
      return 'Слишком много писем подряд. Подожди немного и попробуй снова.';
    }
    if (b.contains('provider is not enabled') || b.contains('provider_disabled')) {
      return 'Этот способ входа ещё не включён на сервере';
    }
    if (b.contains('refresh token')) return 'Вход устарел, войди ещё раз';
    final short = body.length > 160 ? '${body.substring(0, 160)}…' : body;
    return 'Сервер ответил ошибкой: $short';
  }
}

class AuthException implements Exception {
  AuthException(this.message, {this.status, this.offline = false});
  final String message;
  final int? status;

  /// No network: keep the saved session and try later.
  final bool offline;

  @override
  String toString() => message;
}
