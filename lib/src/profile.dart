import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'group_config.dart';

const String kAvatarBucket = 'avatars';

/// Link to an avatar photo kept in Supabase Storage.
String avatarUrl(String path, {String? baseUrl}) =>
    '${baseUrl ?? kSupabaseUrl}/storage/v1/object/public/$kAvatarBucket/$path';

enum Gender {
  male('male', 'Мужской'),
  female('female', 'Женский');

  const Gender(this.code, this.label);
  final String code;
  final String label;

  static Gender? fromCode(Object? c) => Gender.values.where((g) => g.code == c).firstOrNull;
}

/// "Пол", "лет": 21 год, 23 года, 25 лет.
String formatAge(int age) {
  final n10 = age % 10;
  final n100 = age % 100;
  final word = (n10 == 1 && n100 != 11)
      ? 'год'
      : (n10 >= 2 && n10 <= 4 && (n100 < 12 || n100 > 14))
      ? 'года'
      : 'лет';
  return '$age $word';
}

/// The signed-in user's own profile. Everything is optional.
class Profile {
  const Profile({
    this.name,
    this.avatarPath,
    this.birthYear,
    this.gender,
    this.phone,
    this.showPhone = false,
    this.hobbies,
    this.profession,
  });

  final String? name;
  final String? avatarPath;
  final int? birthYear;
  final Gender? gender;
  final String? phone;

  /// Other members of the user's groups may see the phone number.
  final bool showPhone;
  final String? hobbies;
  final String? profession;

  int? ageAt(DateTime now) => birthYear == null ? null : now.year - birthYear!;

  Profile copyWith({String? avatarPath, bool clearAvatar = false}) => Profile(
    name: name,
    avatarPath: clearAvatar ? null : (avatarPath ?? this.avatarPath),
    birthYear: birthYear,
    gender: gender,
    phone: phone,
    showPhone: showPhone,
    hobbies: hobbies,
    profession: profession,
  );

  factory Profile.fromJson(Map<String, dynamic> j) => Profile(
    name: _text(j['name']),
    avatarPath: _text(j['avatar_path']),
    birthYear: (j['birth_year'] as num?)?.toInt(),
    gender: Gender.fromCode(j['gender']),
    phone: _text(j['phone']),
    showPhone: j['show_phone'] == true,
    hobbies: _text(j['hobbies']),
    profession: _text(j['profession']),
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'avatar_path': avatarPath,
    'birth_year': birthYear,
    'gender': gender?.code,
    'phone': phone,
    'show_phone': showPhone,
    'hobbies': hobbies,
    'profession': profession,
  };
}

/// What other members of a group see about a person who signed in.
class MemberProfile {
  const MemberProfile({
    required this.memberId,
    this.name,
    this.avatarPath,
    this.age,
    this.gender,
    this.hobbies,
    this.profession,
    this.phone,
  });

  final String memberId;
  final String? name;
  final String? avatarPath;
  final int? age;
  final Gender? gender;
  final String? hobbies;
  final String? profession;

  /// Only when the person chose to show it.
  final String? phone;

  bool get hasDetails => age != null || gender != null || hobbies != null || profession != null || phone != null;

  factory MemberProfile.fromJson(Map<String, dynamic> j) => MemberProfile(
    memberId: j['member_id'] as String,
    name: _text(j['name']),
    avatarPath: _text(j['avatar_path']),
    age: (j['age'] as num?)?.toInt(),
    gender: Gender.fromCode(j['gender']),
    hobbies: _text(j['hobbies']),
    profession: _text(j['profession']),
    phone: _text(j['phone']),
  );

  Map<String, dynamic> toJson() => {
    'member_id': memberId,
    'name': name,
    'avatar_path': avatarPath,
    'age': age,
    'gender': gender?.code,
    'hobbies': hobbies,
    'profession': profession,
    'phone': phone,
  };
}

String? _text(Object? v) => v is String && v.trim().isNotEmpty ? v.trim() : null;

class ProfileException implements Exception {
  ProfileException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Reads and saves the profile and its photo in Supabase (see
/// supabase/profiles.sql). Keeps a copy on the phone for use offline.
class ProfileApi {
  ProfileApi({http.Client? client, String? url, String? key})
    : _client = client ?? http.Client(),
      _url = url ?? kSupabaseUrl,
      _key = key ?? kSupabaseKey;

  static const _cacheKey = 'profile_v1';

  final http.Client _client;
  final String _url;
  final String _key;

  String urlOf(String path) => avatarUrl(path, baseUrl: _url);

  Map<String, String> _headers(String accessToken, [String contentType = 'application/json']) => {
    'apikey': _key,
    'Authorization': 'Bearer $accessToken',
    'Content-Type': contentType,
  };

  /// The profile as last saved on this phone (for the same user).
  Future<Profile?> cached(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_cacheKey);
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['user_id'] != userId) return null;
      return Profile.fromJson(j);
    } on Object {
      return null;
    }
  }

  Future<void> _cache(String userId, Profile p) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_cacheKey, jsonEncode({...p.toJson(), 'user_id': userId}));
  }

  Future<void> forget() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cacheKey);
  }

  /// The user's profile from the server, or an empty one if none yet.
  Future<Profile> load(String accessToken, String userId) async {
    final r = await _send(
      () =>
          _client.get(Uri.parse('$_url/rest/v1/profiles?select=*&user_id=eq.$userId'), headers: _headers(accessToken)),
    );
    final list = jsonDecode(utf8.decode(r.bodyBytes)) as List;
    final p = list.isEmpty ? const Profile() : Profile.fromJson(list.first as Map<String, dynamic>);
    await _cache(userId, p);
    return p;
  }

  Future<void> save(String accessToken, String userId, Profile p) async {
    await _send(
      () => _client.post(
        Uri.parse('$_url/rest/v1/profiles?on_conflict=user_id'),
        headers: {..._headers(accessToken), 'Prefer': 'resolution=merge-duplicates,return=minimal'},
        body: jsonEncode({...p.toJson(), 'user_id': userId, 'updated_at': DateTime.now().toUtc().toIso8601String()}),
      ),
    );
    await _cache(userId, p);
  }

  /// Uploads a new photo and returns its path. The old one is not touched.
  Future<String> uploadAvatar(String accessToken, String userId, List<int> bytes, {bool png = false}) async {
    final path = '$userId/${_randomName()}.${png ? 'png' : 'jpg'}';
    final r = await _client
        .post(
          Uri.parse('$_url/storage/v1/object/$kAvatarBucket/$path'),
          headers: _headers(accessToken, png ? 'image/png' : 'image/jpeg'),
          body: bytes,
        )
        .timeout(const Duration(seconds: 60));
    if (r.statusCode >= 300) {
      final body = utf8.decode(r.bodyBytes);
      if (body.contains('Bucket not found')) {
        throw ProfileException('На сервере нет хранилища для фото: выполни supabase/profiles.sql в Supabase');
      }
      if (r.statusCode == 413 || body.contains('maximum allowed size')) {
        throw ProfileException('Фото слишком большое (больше 5 МБ)');
      }
      throw ProfileException('Фото не загрузилось: ${_short(body)}');
    }
    return path;
  }

  Future<void> deleteAvatar(String accessToken, String path) async {
    try {
      await _client
          .delete(Uri.parse('$_url/storage/v1/object/$kAvatarBucket/$path'), headers: _headers(accessToken))
          .timeout(const Duration(seconds: 20));
    } on Object {
      // A leftover file is harmless.
    }
  }

  Future<http.Response> _send(Future<http.Response> Function() call) async {
    if (_url.isEmpty || _key.isEmpty) throw ProfileException('Сервер ещё не подключён');
    final http.Response r;
    try {
      r = await call().timeout(const Duration(seconds: 20));
    } on Object {
      throw ProfileException('Нет связи с сервером. Попробуй, когда будет интернет.');
    }
    if (r.statusCode >= 300) {
      final body = utf8.decode(r.bodyBytes);
      if (body.contains('profiles') && (body.contains('does not exist') || body.contains('PGRST205'))) {
        throw ProfileException('На сервере нет таблицы профилей: выполни supabase/profiles.sql в Supabase');
      }
      throw ProfileException('Сервер ответил ошибкой: ${_short(body)}');
    }
    return r;
  }

  static String _short(String s) => s.length > 160 ? '${s.substring(0, 160)}…' : s;

  static String _randomName() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
}

/// Profiles of group members, kept on the phone per group for use offline.
class MemberProfileCache {
  static String _key(String code) => 'member_profiles_v1_${code.toUpperCase()}';

  Future<Map<String, MemberProfile>> load(String code) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(code));
    if (raw == null) return {};
    try {
      return {
        for (final j in jsonDecode(raw) as List)
          (j as Map<String, dynamic>)['member_id'] as String: MemberProfile.fromJson(j),
      };
    } on Object {
      return {};
    }
  }

  Future<void> save(String code, Iterable<MemberProfile> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(code), jsonEncode([for (final p in list) p.toJson()]));
  }
}
