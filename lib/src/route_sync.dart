import 'dart:convert';

import 'package:http/http.dart' as http;

import 'group_config.dart';
import 'route_store.dart';

/// One route as the cloud keeps it (table user_routes, see supabase/auth.sql).
class CloudRoute {
  const CloudRoute({required this.id, required this.updatedAt, this.data, this.deleted = false});

  final String id;
  final DateTime updatedAt;
  final Map<String, dynamic>? data;
  final bool deleted;

  factory CloudRoute.fromJson(Map<String, dynamic> j) => CloudRoute(
    id: j['id'] as String,
    updatedAt: DateTime.parse(j['updated_at'] as String),
    data: j['data'] as Map<String, dynamic>?,
    deleted: j['deleted'] == true,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'data': data,
    'deleted': deleted,
  };
}

/// The outcome of comparing the phone's routes with the cloud.
class SyncPlan {
  const SyncPlan({required this.local, required this.upload});

  /// The phone's route list after the sync.
  final List<SavedRoute> local;

  /// What to send to the cloud.
  final List<CloudRoute> upload;
}

/// Merges the phone's and the cloud's routes: for each route the copy changed
/// last wins, and a deletion counts as a change.
SyncPlan planSync({
  required List<SavedRoute> local,
  required Map<String, DateTime> localDeleted,
  required List<CloudRoute> remote,
}) {
  final remoteById = {for (final r in remote) r.id: r};
  final result = <SavedRoute>[];
  final upload = <CloudRoute>[];
  final seen = <String>{};

  for (final route in local) {
    final id = route.id;
    if (id == null) continue;
    seen.add(id);
    final cloud = remoteById[id];
    if (cloud == null || route.updatedAt.isAfter(cloud.updatedAt)) {
      result.add(route);
      upload.add(CloudRoute(id: id, updatedAt: route.updatedAt, data: route.toCloudJson()));
    } else if (cloud.deleted) {
      // Deleted on another phone after the last change here.
    } else if (cloud.updatedAt.isAfter(route.updatedAt) && cloud.data != null) {
      result.add(_fromCloud(cloud) ?? route);
    } else {
      result.add(route);
    }
  }

  for (final e in localDeleted.entries) {
    if (seen.contains(e.key)) continue; // Saved again later.
    final cloud = remoteById[e.key];
    seen.add(e.key);
    if (cloud == null) continue; // Never reached the cloud.
    if (cloud.deleted) continue; // Already gone there.
    if (cloud.updatedAt.isAfter(e.value)) {
      // Changed on another phone after it was deleted here: keep it.
      final r = _fromCloud(cloud);
      if (r != null) result.add(r);
    } else {
      upload.add(CloudRoute(id: e.key, updatedAt: e.value, deleted: true));
    }
  }

  for (final cloud in remote) {
    if (seen.contains(cloud.id) || cloud.deleted) continue;
    final r = _fromCloud(cloud);
    if (r != null) result.add(r);
  }

  result.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return SyncPlan(local: result, upload: upload);
}

SavedRoute? _fromCloud(CloudRoute c) {
  final data = c.data;
  if (data == null) return null;
  try {
    return SavedRoute.fromJson({...data, 'id': c.id, 'offlineRegionId': null}).copyWith(updatedAt: c.updatedAt);
  } on Object {
    return null;
  }
}

/// Backs up "Мои маршруты" to the account and brings them to a new phone.
class RouteSync {
  RouteSync({http.Client? client, String? url, String? key, RouteStore? store})
    : _client = client ?? http.Client(),
      _url = url ?? kSupabaseUrl,
      _key = key ?? kSupabaseKey,
      _store = store ?? RouteStore();

  final http.Client _client;
  final String _url;
  final String _key;
  final RouteStore _store;

  /// Syncs both ways. Returns true if the phone's list changed.
  Future<bool> sync(String accessToken) async {
    final headers = {'apikey': _key, 'Authorization': 'Bearer $accessToken', 'Content-Type': 'application/json'};
    final got = await _client
        .get(Uri.parse('$_url/rest/v1/user_routes?select=id,data,updated_at,deleted'), headers: headers)
        .timeout(const Duration(seconds: 30));
    if (got.statusCode >= 300) throw Exception('routes: ${got.statusCode} ${got.body}');
    final remote = [
      for (final j in jsonDecode(utf8.decode(got.bodyBytes)) as List) CloudRoute.fromJson(j as Map<String, dynamic>),
    ];

    final before = await _store.all();
    final plan = planSync(local: before, localDeleted: await _store.deleted(), remote: remote);

    if (plan.upload.isNotEmpty) {
      final sent = await _client
          .post(
            Uri.parse('$_url/rest/v1/user_routes?on_conflict=user_id,id'),
            headers: {...headers, 'Prefer': 'resolution=merge-duplicates,return=minimal'},
            body: jsonEncode([for (final c in plan.upload) c.toJson()]),
          )
          .timeout(const Duration(seconds: 60));
      if (sent.statusCode >= 300) throw Exception('routes upload: ${sent.statusCode} ${sent.body}');
    }
    // Deletions are now in the cloud: no need to remember them.
    await _store.replaceAll(plan.local, const {});

    String sig(List<SavedRoute> l) => [for (final r in l) '${r.id}@${r.updatedAt.toIso8601String()}'].join(',');
    return sig(before) != sig(plan.local);
  }
}
