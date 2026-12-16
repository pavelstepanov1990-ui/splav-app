import 'dart:convert';

import 'package:http/http.dart' as http;

import 'geo.dart';
import 'group_config.dart';
import 'profile.dart';

/// One member of a trip group, as the server last heard from them.
class MemberStatus {
  const MemberStatus({
    required this.memberId,
    required this.name,
    this.position,
    this.accuracyM,
    this.alongM,
    this.remainingM,
    this.avgSpeedKmh,
    this.startedAt,
    this.positionAt,
  });

  final String memberId;
  final String name;
  final GeoPoint? position;
  final double? accuracyM;
  final double? alongM;
  final double? remainingM;
  final double? avgSpeedKmh;
  final DateTime? startedAt;
  final DateTime? positionAt;

  factory MemberStatus.fromJson(Map<String, dynamic> j) {
    final lat = (j['lat'] as num?)?.toDouble();
    final lon = (j['lon'] as num?)?.toDouble();
    return MemberStatus(
      memberId: j['member_id'] as String,
      name: j['name'] as String,
      position: lat == null || lon == null ? null : GeoPoint(lat, lon),
      accuracyM: (j['accuracy_m'] as num?)?.toDouble(),
      alongM: (j['along_m'] as num?)?.toDouble(),
      remainingM: (j['remaining_m'] as num?)?.toDouble(),
      avgSpeedKmh: (j['avg_speed_kmh'] as num?)?.toDouble(),
      startedAt: _time(j['started_at']),
      positionAt: _time(j['position_at']),
    );
  }

  Map<String, dynamic> toJson() => {
        'member_id': memberId,
        'name': name,
        'lat': position?.lat,
        'lon': position?.lon,
        'accuracy_m': accuracyM,
        'along_m': alongM,
        'remaining_m': remainingM,
        'avg_speed_kmh': avgSpeedKmh,
        'started_at': startedAt?.toUtc().toIso8601String(),
        'position_at': positionAt?.toUtc().toIso8601String(),
      };
}

/// The whole group as last fetched from the server.
class GroupStatus {
  const GroupStatus({
    required this.code,
    required this.name,
    required this.leaderId,
    required this.routeVersion,
    required this.members,
    required this.fetchedAt,
    this.tripDate,
    this.tripEndDate,
    this.finished = false,
  });

  final DateTime? tripDate;
  final DateTime? tripEndDate;
  final bool finished;

  final String code;
  final String name;
  final String leaderId;
  final int routeVersion;
  final List<MemberStatus> members;

  /// When this phone got the status, by the phone's clock.
  final DateTime fetchedAt;

  factory GroupStatus.fromJson(Map<String, dynamic> j, {DateTime? fetchedAt}) => GroupStatus(
        code: j['code'] as String,
        name: j['name'] as String,
        leaderId: j['leader_id'] as String,
        routeVersion: (j['route_version'] as num?)?.toInt() ?? 1,
        members: [
          for (final m in (j['members'] as List? ?? const []))
            MemberStatus.fromJson(m as Map<String, dynamic>),
        ],
        fetchedAt: fetchedAt ?? _time(j['fetched_at']) ?? DateTime.now(),
        tripDate: _time(j['trip_date']),
        tripEndDate: _time(j['trip_end_date']),
        finished: j['finished'] == true || j['finished_at'] is String,
      );

  Map<String, dynamic> toJson() => {
        'code': code,
        'name': name,
        'leader_id': leaderId,
        'route_version': routeVersion,
        'members': [for (final m in members) m.toJson()],
        'fetched_at': fetchedAt.toUtc().toIso8601String(),
        'trip_date': tripDate == null ? null : _isoDate(tripDate!),
        'trip_end_date': tripEndDate == null ? null : _isoDate(tripEndDate!),
        'finished': finished,
      };
}

/// What a member gets on joining: the group and the leader's route.
class JoinedGroup {
  const JoinedGroup({
    required this.code,
    required this.name,
    required this.leaderId,
    required this.route,
    required this.routeVersion,
    this.tripDate,
    this.tripEndDate,
    this.finished = false,
  });

  final DateTime? tripDate;
  final DateTime? tripEndDate;
  final bool finished;

  final String code;
  final String name;
  final String leaderId;
  final Map<String, dynamic> route;
  final int routeVersion;
}

/// A position report: where this phone is and how the trip goes.
class PositionReport {
  const PositionReport({
    required this.position,
    required this.accuracyM,
    required this.alongM,
    required this.remainingM,
    required this.avgSpeedKmh,
    required this.startedAt,
    required this.positionAt,
  });

  final GeoPoint position;
  final double accuracyM;
  final double alongM;

  /// Null on a trip with no finish: then [alongM] is the distance paddled.
  final double? remainingM;
  final double? avgSpeedKmh;
  final DateTime startedAt;
  final DateTime positionAt;

  Map<String, dynamic> toJson() => {
        'lat': position.lat,
        'lon': position.lon,
        'accuracy_m': accuracyM,
        'along_m': alongM,
        'remaining_m': remainingM,
        'avg_speed_kmh': avgSpeedKmh,
        'started_at': startedAt.toUtc().toIso8601String(),
        'position_at': positionAt.toUtc().toIso8601String(),
      };

  factory PositionReport.fromJson(Map<String, dynamic> j) => PositionReport(
        position: GeoPoint((j['lat'] as num).toDouble(), (j['lon'] as num).toDouble()),
        accuracyM: (j['accuracy_m'] as num).toDouble(),
        alongM: (j['along_m'] as num).toDouble(),
        remainingM: (j['remaining_m'] as num?)?.toDouble(),
        avgSpeedKmh: (j['avg_speed_kmh'] as num?)?.toDouble(),
        startedAt: DateTime.parse(j['started_at'] as String),
        positionAt: DateTime.parse(j['position_at'] as String),
      );
}

/// Talks to the trip-group functions in Supabase (see supabase/schema.sql).
///
/// Uses plain HTTPS calls to Supabase's REST endpoint, so it needs no extra
/// native packages. Every call needs a network; callers treat a failure as
/// "no signal right now" and try again later.
/// Supabase Storage bucket for chat photos and videos.
const String kMediaBucket = 'trip-media';

class GroupApi {
  GroupApi({http.Client? client, String? url, String? key, this.accessToken})
      : _client = client ?? http.Client(),
        _url = url ?? kSupabaseUrl,
        _key = key ?? kSupabaseKey;

  /// The signed-in user's key, so the server links the group to the
  /// account. Returns null when nobody is signed in.
  final Future<String?> Function()? accessToken;

  final http.Client _client;
  final String _url;
  final String _key;

  bool get isConfigured => _url.isNotEmpty && _key.isNotEmpty;

  Future<String> createGroup({
    required String name,
    required String memberId,
    required String token,
    required String memberName,
    required Map<String, dynamic> route,
    DateTime? tripDate,
    DateTime? tripEndDate,
  }) async {
    final code = await _rpc('trip_create_group', {
      if (tripDate != null) 'p_trip_date': _isoDate(tripDate),
      if (tripDate != null && tripEndDate != null) 'p_trip_end_date': _isoDate(tripEndDate),
      'p_name': name,
      'p_member_id': memberId,
      'p_token': token,
      'p_member_name': memberName,
      'p_route': route,
    });
    return code as String;
  }

  Future<JoinedGroup> joinGroup({
    required String code,
    required String memberId,
    required String token,
    required String memberName,
  }) async {
    final j = await _rpc('trip_join_group', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_member_name': memberName,
    }) as Map<String, dynamic>;
    return JoinedGroup(
      code: j['code'] as String,
      name: j['name'] as String,
      leaderId: j['leader_id'] as String,
      route: j['route'] as Map<String, dynamic>,
      routeVersion: (j['route_version'] as num).toInt(),
      tripDate: _time(j['trip_date']),
      tripEndDate: _time(j['trip_end_date']),
      finished: j['finished_at'] is String,
    );
  }

  /// All groups of this phone, as raw rows (see Membership.fromJson).
  Future<List<Map<String, dynamic>>> myGroups(String memberId, String token) async {
    final j = await _rpc('trip_my_groups', {'p_member_id': memberId, 'p_token': token});
    return [for (final g in (j as List? ?? const [])) g as Map<String, dynamic>];
  }

  /// Leader only: rename, set or clear the date, finish or reopen the trip.
  Future<void> updateGroup(
    String code,
    String memberId,
    String token, {
    String? name,
    DateTime? tripDate,
    DateTime? tripEndDate,
    bool clearDate = false,
    bool? finished,
  }) async {
    await _rpc('trip_update_group', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_name': name,
      'p_trip_date': tripDate == null ? null : _isoDate(tripDate),
      'p_clear_date': clearDate,
      'p_finished': finished,
      if (tripDate != null && tripEndDate != null) 'p_trip_end_date': _isoDate(tripEndDate),
    });
  }

  Future<int> updateRoute(String code, String memberId, String token, Map<String, dynamic> route) async {
    final v = await _rpc('trip_update_route', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_route': route,
    });
    return (v as num).toInt();
  }

  Future<(Map<String, dynamic>, int)> fetchRoute(String code, String memberId, String token) async {
    final j = await _rpc('trip_route', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
    }) as Map<String, dynamic>;
    return (j['route'] as Map<String, dynamic>, (j['route_version'] as num).toInt());
  }

  Future<void> report(String code, String memberId, String token, PositionReport r) async {
    await _rpc('trip_report', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_lat': r.position.lat,
      'p_lon': r.position.lon,
      'p_accuracy_m': r.accuracyM,
      'p_along_m': r.alongM,
      'p_remaining_m': r.remainingM,
      'p_avg_speed_kmh': r.avgSpeedKmh,
      'p_started_at': r.startedAt.toUtc().toIso8601String(),
      'p_position_at': r.positionAt.toUtc().toIso8601String(),
    });
  }

  Future<GroupStatus> status(String code, String memberId, String token) async {
    final j = await _rpc('trip_status', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
    }) as Map<String, dynamic>;
    return GroupStatus.fromJson(j, fetchedAt: DateTime.now());
  }

  Future<void> leave(String code, String memberId, String token) async {
    await _rpc('trip_leave', {'p_code': code, 'p_member_id': memberId, 'p_token': token});
  }

  /// Sends one chat message. Sending the same [clientId] again is safe.
  Future<Map<String, dynamic>> sendMessage(
      String code, String memberId, String token, String clientId, String body, DateTime writtenAt,
      {Map<String, dynamic>? media}) async {
    final j = await _rpc('trip_send_message', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_client_id': clientId,
      'p_body': body,
      'p_written_at': writtenAt.toUtc().toIso8601String(),
      'p_media': ?media,
    });
    return j as Map<String, dynamic>;
  }

  /// Where to upload one photo or video of the group ("CODE/random.jpg").
  Future<String> mediaTicket(String code, String memberId, String token, String ext) async {
    final j = await _rpc('trip_media_ticket', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_ext': ext,
    });
    return j as String;
  }

  /// Uploads a file to the path from [mediaTicket]. Uploading the same path
  /// again after a dropped connection is fine.
  Future<void> uploadMedia(String path, List<int> bytes, String contentType) async {
    if (!isConfigured) throw GroupException('Групповой режим ещё не подключён к серверу');
    final headers = await _headers(contentType);
    final response = await _client
        .post(Uri.parse('$_url/storage/v1/object/$kMediaBucket/$path'), headers: headers, body: bytes)
        .timeout(Duration(seconds: 30 + bytes.length ~/ 20000));
    if (response.statusCode < 300) return;
    final body = utf8.decode(response.bodyBytes);
    // Uploaded before, the answer just got lost.
    if (response.statusCode == 409 || body.contains('already exists') || body.contains('Duplicate')) return;
    if (response.statusCode == 413 || body.contains('maximum allowed size')) {
      throw GroupException('Файл слишком большой (больше 25 МБ)');
    }
    if (body.contains('Bucket not found')) {
      throw GroupException('На сервере нет хранилища для фото: выполни supabase/group_chat.sql в Supabase');
    }
    throw GroupException(_explain(body));
  }

  /// Deletes a chat message (own, or any for the leader). Returns the path
  /// of its file on the server, if it had one, to be removed with [deleteMedia].
  Future<String?> deleteMessage(String code, String memberId, String token, int messageId) async {
    final j = await _rpc('trip_delete_message', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_message_id': messageId,
    });
    return (j as Map<String, dynamic>?)?['path'] as String?;
  }

  /// Ids of messages deleted since [since] (server time), and the server
  /// time to ask from next.
  Future<(List<int>, String)> deletedMessages(String code, String memberId, String token, String? since) async {
    final j = await _rpc('trip_deleted_messages', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_since': since,
    }) as Map<String, dynamic>;
    return ([for (final id in j['ids'] as List? ?? const []) (id as num).toInt()], j['server_time'] as String);
  }

  /// Removes the file of a deleted message from the server.
  Future<void> deleteMedia(String path) async {
    if (!isConfigured) throw GroupException('Групповой режим ещё не подключён к серверу');
    final response = await _client
        .delete(Uri.parse('$_url/storage/v1/object/$kMediaBucket/$path'), headers: await _headers('application/json'))
        .timeout(const Duration(seconds: 20));
    // 404/400 "not found": already gone.
    if (response.statusCode < 300 || response.statusCode == 404 || response.statusCode == 400) return;
    throw GroupException(_explain(utf8.decode(response.bodyBytes)));
  }

  /// Photos and "about me" of members who signed in (supabase/profiles.sql).
  Future<List<MemberProfile>> memberProfiles(String code, String memberId, String token) async {
    final j = await _rpc('trip_member_profiles', {'p_code': code, 'p_member_id': memberId, 'p_token': token});
    return [for (final m in (j as List? ?? const [])) MemberProfile.fromJson(m as Map<String, dynamic>)];
  }

  /// Link to a photo or video of the group.
  String mediaUrl(String path) => '$_url/storage/v1/object/public/$kMediaBucket/$path';

  /// Chat messages newer than [afterId], oldest first.
  Future<List<Map<String, dynamic>>> messagesSince(String code, String memberId, String token, int afterId) async {
    final j = await _rpc('trip_messages_since', {
      'p_code': code,
      'p_member_id': memberId,
      'p_token': token,
      'p_after_id': afterId,
    });
    return [for (final m in (j as List? ?? const [])) m as Map<String, dynamic>];
  }

  Future<Object?> _rpc(String fn, Map<String, dynamic> args) async {
    if (!isConfigured) {
      throw GroupException('Групповой режим ещё не подключён к серверу');
    }
    final headers = await _headers('application/json');
    final response = await _client
        .post(Uri.parse('$_url/rest/v1/rpc/$fn'), headers: headers, body: jsonEncode(args))
        .timeout(const Duration(seconds: 15));
    if (response.statusCode >= 300) {
      throw GroupException(_explain(utf8.decode(response.bodyBytes)));
    }
    final body = utf8.decode(response.bodyBytes);
    return body.isEmpty ? null : jsonDecode(body);
  }

  Future<Map<String, String>> _headers(String contentType) async {
    String? user;
    try {
      user = await accessToken?.call();
    } on Object {
      user = null;
    }
    return {
      'apikey': _key,
      'Content-Type': contentType,
      // A signed-in user's key goes in Authorization. Without one, old-style
      // keys are JWTs and also go there; new "sb_publishable_" keys must
      // only be sent as apikey.
      if (user != null)
        'Authorization': 'Bearer $user'
      else if (_key.startsWith('eyJ'))
        'Authorization': 'Bearer $_key',
    };
  }

  static String _explain(String body) {
    if (body.contains('group not found')) return 'Группа с таким кодом не найдена';
    if (body.contains('not a member')) return 'Ты больше не в этой группе';
    if (body.contains('only the leader can change the route')) return 'Маршрут меняет только ведущий';
    if (body.contains('only the leader')) return 'Группу меняет только ведущий';
    if (body.contains('not allowed to delete')) return 'Удалять можно свои сообщения, ведущий — любые';
    if (body.contains('trip_send_message') ||
        body.contains('trip_delete_message') ||
        body.contains('trip_deleted_messages') ||
        body.contains('trip_messages_since') ||
        body.contains('trip_media_ticket') ||
        body.contains('p_media')) {
      return 'На сервере нет чата: выполни supabase/group_chat.sql в Supabase';
    }
    if (body.contains('trip_my_groups') ||
        body.contains('trip_update_group') ||
        body.contains('p_trip_date') ||
        body.contains('p_trip_end_date')) {
      return 'На сервере нет функций для нескольких групп: выполни supabase/groups_v2.sql в Supabase';
    }
    final short = body.length > 160 ? '${body.substring(0, 160)}…' : body;
    return 'Сервер ответил ошибкой: $short';
  }
}

class GroupException implements Exception {
  GroupException(this.message);
  final String message;
  @override
  String toString() => message;
}

DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v) : null;

String _isoDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
