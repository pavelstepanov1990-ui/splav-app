import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'geo.dart';

/// Builds routes along rivers with the public BRouter server.
///
/// BRouter (https://github.com/abrensch/brouter, MIT) routes on OpenStreetMap
/// waterways with its `river` profile. The route is built online, then saved
/// on the phone so navigation works without a network.
class BRouterClient {
  BRouterClient({http.Client? client, this.baseUrl = 'https://brouter.de/brouter'})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String baseUrl;

  /// Returns the river route through [waypoints] (start, optional middle
  /// points, finish).
  Future<List<GeoPoint>> riverRoute(List<GeoPoint> waypoints) async {
    if (waypoints.length < 2) {
      throw ArgumentError('Нужно минимум две точки: старт и финиш');
    }
    final lonlats = waypoints
        .map((p) => '${p.lon.toStringAsFixed(6)},${p.lat.toStringAsFixed(6)}')
        .join('|');
    final uri = Uri.parse(
      '$baseUrl?lonlats=$lonlats&profile=river&alternativeidx=0&format=geojson',
    );
    // The public server is sometimes slow or drops a request, so try twice
    // before telling the user.
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 2));
      final http.Response response;
      try {
        response = await _client.get(uri).timeout(const Duration(seconds: 60));
      } on TimeoutException {
        lastError = BRouterException('Сервер маршрутов долго не отвечает. Попробуй ещё раз через минуту.');
        continue;
      } on Object catch (e) {
        lastError = BRouterException(
            'Не достучался до сервера маршрутов (brouter.de). Проверь интернет и попробуй ещё раз. ($e)');
        continue;
      }
      if (response.statusCode >= 500 && !_isRoutingError(response.body)) {
        lastError = BRouterException(
            'Сервер маршрутов перегружен (ошибка ${response.statusCode}). Попробуй ещё раз через минуту.');
        continue;
      }
      if (response.statusCode != 200) {
        throw BRouterException(_explain(response.body));
      }
      try {
        return parseGeoJson(response.body);
      } on Object {
        throw BRouterException('Сервер маршрутов прислал непонятный ответ. Попробуй ещё раз.');
      }
    }
    throw lastError!;
  }

  static bool _isRoutingError(String body) =>
      body.contains('not mapped') ||
      body.contains('no track found') ||
      body.contains('from-position') ||
      body.contains('to-position') ||
      body.contains('via-position');

  /// Parses BRouter's GeoJSON answer into route points.
  static List<GeoPoint> parseGeoJson(String body) {
    final json = jsonDecode(body) as Map<String, dynamic>;
    final features = json['features'] as List<dynamic>;
    final geometry = (features.first as Map<String, dynamic>)['geometry'] as Map<String, dynamic>;
    final coords = geometry['coordinates'] as List<dynamic>;
    return [
      for (final c in coords)
        GeoPoint(((c as List)[1] as num).toDouble(), (c[0] as num).toDouble()),
    ];
  }

  static String _explain(String body) {
    if (body.contains('not mapped') || body.contains('no track found')) {
      return 'Не нашёл реку рядом с точкой. Поставь точку прямо на воду.';
    }
    if (body.contains('from-position')) {
      return 'Старт далеко от реки. Поставь точку прямо на воду.';
    }
    if (body.contains('to-position')) {
      return 'Финиш далеко от реки. Поставь точку прямо на воду.';
    }
    final short = body.length > 160 ? '${body.substring(0, 160)}…' : body;
    return 'Маршрут не построился: $short';
  }
}

class BRouterException implements Exception {
  BRouterException(this.message);
  final String message;
  @override
  String toString() => message;
}
