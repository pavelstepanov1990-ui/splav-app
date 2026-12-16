import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'geo.dart';
import 'group_store.dart' show formatIsoDate;

/// Weather forecast for the place and days of a trip.
///
/// Data: Open-Meteo (https://open-meteo.com), no key, CC BY 4.0. Its free
/// tier is for non-commercial apps (no ads, no subscriptions). Before the
/// app gets ads or paid features, switch to an Open-Meteo paid plan (same
/// request with an `apikey`, host customer-api.open-meteo.com) or to MET
/// Norway through our own server.

/// How many days ahead the forecast reaches: today plus 15 more.
const int forecastDays = 16;

/// One day of the forecast.
class WeatherDay {
  const WeatherDay({
    required this.date,
    required this.code,
    required this.tMax,
    required this.tMin,
    required this.precipMm,
    this.precipChance,
    required this.windMs,
    this.gustMs,
  });

  final DateTime date;

  /// WMO weather code (0 clear … 95–99 thunderstorm).
  final int code;
  final double tMax;
  final double tMin;
  final double precipMm;

  /// Chance of rain or snow, %.
  final int? precipChance;

  /// Strongest mean wind of the day, m/s.
  final double windMs;

  /// Strongest gust of the day, m/s.
  final double? gustMs;

  String get icon => weatherIcon(code);
  String get label => weatherLabel(code);

  /// Things a paddler should know about this day, or empty.
  List<String> get warnings => [
        if (code >= 95) 'гроза — на воду лучше не выходить',
        if (windMs >= 10 || (gustMs ?? 0) >= 15) 'сильный ветер — на открытой воде волна',
        if (precipMm >= 10) 'сильный дождь — вода может подняться',
        if (tMin <= 0) 'ночью мороз',
      ];

  Map<String, dynamic> toJson() => {
        'date': formatIsoDate(date),
        'code': code,
        'tmax': tMax,
        'tmin': tMin,
        'precip': precipMm,
        'chance': precipChance,
        'wind': windMs,
        'gust': gustMs,
      };

  factory WeatherDay.fromJson(Map<String, dynamic> j) => WeatherDay(
        date: DateTime.parse(j['date'] as String),
        code: (j['code'] as num).toInt(),
        tMax: (j['tmax'] as num).toDouble(),
        tMin: (j['tmin'] as num).toDouble(),
        precipMm: (j['precip'] as num).toDouble(),
        precipChance: (j['chance'] as num?)?.toInt(),
        windMs: (j['wind'] as num).toDouble(),
        gustMs: (j['gust'] as num?)?.toDouble(),
      );
}

String weatherIcon(int code) {
  if (code == 0) return '☀️';
  if (code <= 2) return '🌤';
  if (code == 3) return '☁️';
  if (code == 45 || code == 48) return '🌫';
  if (code >= 51 && code <= 57) return '🌦';
  if ((code >= 71 && code <= 77) || code == 85 || code == 86) return '🌨';
  if (code >= 95) return '⛈';
  return '🌧';
}

String weatherLabel(int code) {
  if (code == 0) return 'ясно';
  if (code <= 2) return 'малооблачно';
  if (code == 3) return 'пасмурно';
  if (code == 45 || code == 48) return 'туман';
  if (code >= 51 && code <= 57) return 'морось';
  if (code == 66 || code == 67) return 'ледяной дождь';
  if (code >= 61 && code <= 65) return 'дождь';
  if (code >= 71 && code <= 77) return 'снег';
  if (code >= 80 && code <= 82) return 'ливень';
  if (code == 85 || code == 86) return 'снегопад';
  if (code >= 95) return 'гроза';
  return 'осадки';
}

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

/// Which part of a trip the forecast can cover today.
class ForecastWindow {
  ForecastWindow._(this.from, this.to, this.availableFrom, this.isPast);

  /// For trip days [start]..[end] (end null = one day) seen on [today].
  factory ForecastWindow.of(DateTime start, DateTime? end, DateTime today) {
    final s = _day(start);
    final e = _day(end != null && end.isAfter(start) ? end : start);
    final t = _day(today);
    final last = t.add(const Duration(days: forecastDays - 1));
    if (e.isBefore(t)) return ForecastWindow._(null, null, null, true);
    if (s.isAfter(last)) {
      return ForecastWindow._(null, null, s.subtract(const Duration(days: forecastDays - 1)), false);
    }
    final from = s.isBefore(t) ? t : s;
    final to = e.isAfter(last) ? last : e;
    // The days after [to] come into range one by one, from tomorrow on.
    final more = e.isAfter(last) ? t.add(const Duration(days: 1)) : null;
    return ForecastWindow._(from, to, more, false);
  }

  /// First and last day we can ask for now; null when none.
  final DateTime? from;
  final DateTime? to;

  /// When the first day not yet covered comes into range; null if all are.
  final DateTime? availableFrom;

  /// The trip is over.
  final bool isPast;

  bool get hasDays => from != null;
}

/// A forecast as fetched, maybe from the phone's cache.
class WeatherForecast {
  const WeatherForecast(this.days, this.fetchedAt);
  final List<WeatherDay> days;
  final DateTime fetchedAt;
}

/// Gets forecasts and keeps the last one per place on the phone, so it can
/// be read on the river without a network.
class WeatherService {
  WeatherService({http.Client? client, this.baseUrl = 'https://api.open-meteo.com/v1/forecast'})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String baseUrl;

  static const _prefsKey = 'weather_cache_v1';

  /// A fresh forecast is reused for this long before asking again.
  static const fresh = Duration(hours: 1);

  /// Forecast for [at] on days [from]..[to]. Returns the saved one when it
  /// is recent, or when the network fails; throws only if there is none.
  Future<WeatherForecast> forecast(GeoPoint at, DateTime from, DateTime to, {DateTime? now}) async {
    final clock = now ?? DateTime.now();
    final key = '${at.lat.toStringAsFixed(2)},${at.lon.toStringAsFixed(2)}';
    final prefs = await SharedPreferences.getInstance();
    final cache = _readCache(prefs);
    final saved = cache[key];
    WeatherForecast? cached;
    if (saved is Map<String, dynamic>) {
      final all = [
        for (final d in (saved['days'] as List)) WeatherDay.fromJson(d as Map<String, dynamic>),
      ];
      final f = _day(from), t = _day(to);
      final days = all.where((d) => !d.date.isBefore(f) && !d.date.isAfter(t)).toList();
      final covers = days.length == t.difference(f).inDays + 1;
      final at = DateTime.parse(saved['at'] as String);
      if (days.isNotEmpty) cached = WeatherForecast(days, at);
      if (covers && clock.difference(at) < fresh) return cached!;
    }
    try {
      final days = await _fetch(at, from, to);
      cache[key] = {'at': clock.toUtc().toIso8601String(), 'days': [for (final d in days) d.toJson()]};
      _prune(cache, clock);
      await prefs.setString(_prefsKey, jsonEncode(cache));
      return WeatherForecast(days, clock);
    } catch (_) {
      if (cached != null) return cached;
      rethrow;
    }
  }

  Future<List<WeatherDay>> _fetch(GeoPoint at, DateTime from, DateTime to) async {
    final uri = Uri.parse(baseUrl).replace(queryParameters: {
      'latitude': at.lat.toStringAsFixed(4),
      'longitude': at.lon.toStringAsFixed(4),
      'daily': 'weather_code,temperature_2m_max,temperature_2m_min,precipitation_sum,'
          'precipitation_probability_max,wind_speed_10m_max,wind_gusts_10m_max',
      'wind_speed_unit': 'ms',
      'timezone': 'auto',
      'start_date': formatIsoDate(from),
      'end_date': formatIsoDate(to),
    });
    final res = await _client.get(uri).timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) {
      throw WeatherException('Сервис погоды ответил ${res.statusCode}');
    }
    return parseOpenMeteo(jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>);
  }

  Map<String, dynamic> _readCache(SharedPreferences prefs) {
    final raw = prefs.getString(_prefsKey);
    if (raw == null) return {};
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  /// Keeps the cache small: places not asked about for 30 days go.
  void _prune(Map<String, dynamic> cache, DateTime now) {
    cache.removeWhere((_, v) {
      final at = v is Map ? DateTime.tryParse('${v['at']}') : null;
      return at == null || now.difference(at) > const Duration(days: 30);
    });
  }
}

/// Days from an Open-Meteo `daily` answer.
List<WeatherDay> parseOpenMeteo(Map<String, dynamic> json) {
  final d = json['daily'] as Map<String, dynamic>?;
  if (d == null) throw WeatherException('Нет прогноза на эти дни');
  final dates = (d['time'] as List).cast<String>();
  double? num_(String k, int i) => ((d[k] as List?)?[i] as num?)?.toDouble();
  final days = <WeatherDay>[];
  for (var i = 0; i < dates.length; i++) {
    final tMax = num_('temperature_2m_max', i), tMin = num_('temperature_2m_min', i);
    if (tMax == null || tMin == null) continue;
    days.add(WeatherDay(
      date: DateTime.parse(dates[i]),
      code: num_('weather_code', i)?.toInt() ?? 3,
      tMax: tMax,
      tMin: tMin,
      precipMm: num_('precipitation_sum', i) ?? 0,
      precipChance: num_('precipitation_probability_max', i)?.round(),
      windMs: num_('wind_speed_10m_max', i) ?? 0,
      gustMs: num_('wind_gusts_10m_max', i),
    ));
  }
  return days;
}

class WeatherException implements Exception {
  WeatherException(this.message);
  final String message;
  @override
  String toString() => message;
}
