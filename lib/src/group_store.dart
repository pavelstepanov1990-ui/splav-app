import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'group_api.dart';
import 'trip_stats.dart';

/// This phone in group trips: a random id and secret, plus the name others see.
class Identity {
  const Identity({required this.memberId, required this.token, required this.name});
  final String memberId;
  final String token;
  final String name;
}

/// The group this phone is in.
class Membership {
  const Membership({
    required this.code,
    required this.name,
    required this.leaderId,
    required this.routeVersion,
  });

  final String code;
  final String name;
  final String leaderId;
  final int routeVersion;

  Membership withRouteVersion(int v) =>
      Membership(code: code, name: name, leaderId: leaderId, routeVersion: v);

  Map<String, dynamic> toJson() =>
      {'code': code, 'name': name, 'leader_id': leaderId, 'route_version': routeVersion};

  factory Membership.fromJson(Map<String, dynamic> j) => Membership(
        code: j['code'] as String,
        name: j['name'] as String,
        leaderId: j['leader_id'] as String,
        routeVersion: (j['route_version'] as num).toInt(),
      );
}

/// When this phone started the current trip, where on the route it was,
/// and how long it has been actually moving (stops left out).
class TripStart {
  TripStart(this.startedAt, this.alongAtStartM, {Duration? moving, this.lastAlongM, this.lastAt})
      : moving = moving ?? Duration.zero;

  final DateTime startedAt;
  final double alongAtStartM;
  Duration moving;
  double? lastAlongM;
  DateTime? lastAt;

  /// Counts the time since the last GPS fix as moving or stopped.
  void addFix(double alongM, DateTime at) {
    final fromAlong = lastAlongM;
    final fromAt = lastAt;
    if (fromAlong != null && fromAt != null) {
      moving += movingPart(fromAlongM: fromAlong, fromAt: fromAt, toAlongM: alongM, toAt: at);
    }
    lastAlongM = alongM;
    lastAt = at;
  }

  /// Time spent stopped since the start.
  Duration stoppedAt(DateTime now) {
    final d = now.difference(startedAt) - moving;
    return d.isNegative ? Duration.zero : d;
  }

  Map<String, dynamic> toJson() => {
        'started_at': startedAt.toUtc().toIso8601String(),
        'along_m': alongAtStartM,
        'moving_s': moving.inSeconds,
        'last_along_m': lastAlongM,
        'last_at': lastAt?.toUtc().toIso8601String(),
      };

  factory TripStart.fromJson(Map<String, dynamic> j) => TripStart(
        DateTime.parse(j['started_at'] as String),
        (j['along_m'] as num).toDouble(),
        moving: Duration(seconds: (j['moving_s'] as num?)?.toInt() ?? 0),
        lastAlongM: (j['last_along_m'] as num?)?.toDouble(),
        lastAt: j['last_at'] is String ? DateTime.tryParse(j['last_at'] as String) : null,
      );
}

/// Keeps group data on the phone, so it all survives a restart with no network.
class GroupStore {
  static const _idKey = 'group_member_id_v1';
  static const _tokenKey = 'group_token_v1';
  static const _nameKey = 'group_name_v1';
  static const _membershipKey = 'group_membership_v1';
  static const _statusKey = 'group_status_v1';
  static const _tripKey = 'trip_start_v1';
  static const _pendingKey = 'group_pending_report_v1';

  /// A trip start older than this belongs to an earlier trip.
  static const tripMaxAge = Duration(hours: 18);

  Future<Identity> identity() async {
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_idKey);
    var token = prefs.getString(_tokenKey);
    if (id == null || token == null) {
      id = _random(16);
      token = _random(32);
      await prefs.setString(_idKey, id);
      await prefs.setString(_tokenKey, token);
    }
    return Identity(memberId: id, token: token, name: prefs.getString(_nameKey) ?? '');
  }

  Future<void> saveName(String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_nameKey, name);
  }

  Future<Membership?> membership() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_membershipKey);
    if (raw == null) return null;
    try {
      return Membership.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> saveMembership(Membership m) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_membershipKey, jsonEncode(m.toJson()));
  }

  Future<GroupStatus?> lastStatus() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_statusKey);
    if (raw == null) return null;
    try {
      return GroupStatus.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> saveStatus(GroupStatus s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_statusKey, jsonEncode(s.toJson()));
  }

  Future<PositionReport?> pendingReport() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingKey);
    if (raw == null) return null;
    try {
      return PositionReport.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> savePendingReport(PositionReport? r) async {
    final prefs = await SharedPreferences.getInstance();
    if (r == null) {
      await prefs.remove(_pendingKey);
    } else {
      await prefs.setString(_pendingKey, jsonEncode(r.toJson()));
    }
  }

  Future<void> leaveGroup() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_membershipKey);
    await prefs.remove(_statusKey);
    await prefs.remove(_pendingKey);
  }

  /// The current trip's start, or null if none or it is from an old trip.
  Future<TripStart?> tripStart() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_tripKey);
    if (raw == null) return null;
    try {
      final start = TripStart.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (DateTime.now().difference(start.startedAt) > tripMaxAge) return null;
      return start;
    } on Object {
      return null;
    }
  }

  Future<void> saveTripStart(TripStart? s) async {
    final prefs = await SharedPreferences.getInstance();
    if (s == null) {
      await prefs.remove(_tripKey);
    } else {
      await prefs.setString(_tripKey, jsonEncode(s.toJson()));
    }
  }

  static String _random(int length) {
    const abc = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random.secure();
    return List.generate(length, (_) => abc[r.nextInt(abc.length)]).join();
  }
}
