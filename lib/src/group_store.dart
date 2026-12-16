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

/// A group this phone is in. A phone can be in many groups (one per trip);
/// one of them is open at a time.
class Membership {
  const Membership({
    required this.code,
    required this.name,
    required this.leaderId,
    required this.routeVersion,
    this.tripDate,
    this.tripEndDate,
    this.finished = false,
    this.memberCount,
  });

  final String code;
  final String name;
  final String leaderId;
  final int routeVersion;

  /// The first day of the trip, if the leader set one.
  final DateTime? tripDate;

  /// The last day of a trip of several days; null for a one-day trip.
  final DateTime? tripEndDate;

  /// The leader ended the trip.
  final bool finished;

  /// People in the group, as last seen on the server.
  final int? memberCount;

  /// The id of this group's route in "Мои маршруты".
  String get routeId => routeIdFor(code);

  static String routeIdFor(String code) => 'group-$code';

  Membership copyWith({
    String? name,
    int? routeVersion,
    DateTime? tripDate,
    DateTime? tripEndDate,
    bool clearDate = false,
    bool? finished,
    int? memberCount,
  }) =>
      Membership(
        code: code,
        name: name ?? this.name,
        leaderId: leaderId,
        routeVersion: routeVersion ?? this.routeVersion,
        tripDate: clearDate ? null : (tripDate ?? this.tripDate),
        // Dates change as a pair: a new start brings its own end (or none).
        tripEndDate: clearDate ? null : (tripDate != null ? tripEndDate : this.tripEndDate),
        finished: finished ?? this.finished,
        memberCount: memberCount ?? this.memberCount,
      );

  Membership withRouteVersion(int v) => copyWith(routeVersion: v);

  Map<String, dynamic> toJson() => {
        'code': code,
        'name': name,
        'leader_id': leaderId,
        'route_version': routeVersion,
        'trip_date': tripDate == null ? null : formatIsoDate(tripDate!),
        'trip_end_date': tripEndDate == null ? null : formatIsoDate(tripEndDate!),
        'finished': finished,
        'members': memberCount,
      };

  factory Membership.fromJson(Map<String, dynamic> j) => Membership(
        code: j['code'] as String,
        name: j['name'] as String,
        leaderId: j['leader_id'] as String,
        routeVersion: (j['route_version'] as num?)?.toInt() ?? 1,
        tripDate: j['trip_date'] is String ? DateTime.tryParse(j['trip_date'] as String) : null,
        tripEndDate: j['trip_end_date'] is String ? DateTime.tryParse(j['trip_end_date'] as String) : null,
        finished: j['finished'] == true || j['finished_at'] is String,
        memberCount: (j['members'] as num?)?.toInt(),
      );
}

/// "2027-01-20" for the server.
String formatIsoDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// "20.01.2027" for people.
String formatDate(DateTime d) =>
    '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';

/// "20.01.2027", "20–22.01.2027", "30.01–02.02.2027", "30.12.2026–02.01.2027".
String formatTripDates(DateTime start, DateTime? end) {
  if (end == null || !end.isAfter(start)) return formatDate(start);
  String two(int v) => v.toString().padLeft(2, '0');
  if (start.year != end.year) return '${formatDate(start)}–${formatDate(end)}';
  if (start.month != end.month) {
    return '${two(start.day)}.${two(start.month)}–${formatDate(end)}';
  }
  return '${two(start.day)}–${formatDate(end)}';
}

/// Groups in the order a guide wants them: upcoming by date first, then
/// groups with no date, then finished ones.
List<Membership> sortGroups(List<Membership> groups) {
  int rank(Membership m) => m.finished ? 2 : (m.tripDate == null ? 1 : 0);
  return [...groups]..sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      if (r != 0) return r;
      final da = a.tripDate, db = b.tripDate;
      if (da != null && db != null) return da.compareTo(db);
      return a.name.compareTo(b.name);
    });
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
  static const _groupsKey = 'groups_v2';
  static const _activeKey = 'active_group_v2';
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

  /// All groups of this phone.
  Future<List<Membership>> groups() async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    return _readGroups(prefs);
  }

  /// The open group, or null.
  Future<Membership?> membership() async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    final code = prefs.getString(_activeKey);
    if (code == null) return null;
    return _readGroups(prefs).where((g) => g.code == code).firstOrNull;
  }

  /// Adds or updates [m] in the list. Does not change which group is open.
  Future<void> saveMembership(Membership m) async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    final list = _readGroups(prefs);
    final i = list.indexWhere((g) => g.code == m.code);
    if (i < 0) {
      list.add(m);
    } else {
      list[i] = m;
    }
    await _writeGroups(prefs, list);
  }

  /// Opens the group with [code], or closes the open one (null). Live data
  /// of the previous group is dropped.
  Future<void> setActive(String? code) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_activeKey) == code) return;
    if (code == null) {
      await prefs.remove(_activeKey);
    } else {
      await prefs.setString(_activeKey, code);
    }
    await prefs.remove(_statusKey);
    await prefs.remove(_pendingKey);
  }

  List<Membership> _readGroups(SharedPreferences prefs) {
    final raw = prefs.getString(_groupsKey);
    if (raw == null) return [];
    try {
      return [for (final j in jsonDecode(raw) as List) Membership.fromJson(j as Map<String, dynamic>)];
    } on Object {
      return [];
    }
  }

  Future<void> _writeGroups(SharedPreferences prefs, List<Membership> list) =>
      prefs.setString(_groupsKey, jsonEncode([for (final g in list) g.toJson()]));

  /// The first version kept a single group.
  Future<void> _migrate(SharedPreferences prefs) async {
    final raw = prefs.getString(_membershipKey);
    if (raw == null) return;
    try {
      final m = Membership.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      final list = _readGroups(prefs)..removeWhere((g) => g.code == m.code);
      list.add(m);
      await _writeGroups(prefs, list);
      await prefs.setString(_activeKey, m.code);
    } on Object {
      // Unreadable: drop it.
    }
    await prefs.remove(_membershipKey);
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

  /// Removes the group with [code] from this phone.
  Future<void> leaveGroup(String code) async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    await _writeGroups(prefs, _readGroups(prefs)..removeWhere((g) => g.code == code));
    if (prefs.getString(_activeKey) == code) {
      await prefs.remove(_activeKey);
      await prefs.remove(_statusKey);
      await prefs.remove(_pendingKey);
    }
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
