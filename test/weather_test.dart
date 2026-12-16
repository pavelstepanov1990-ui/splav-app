import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/weather.dart';
import 'package:splav_app/src/weather_view.dart';

Map<String, dynamic> _answer(List<String> dates) => {
      'daily': {
        'time': dates,
        'weather_code': [for (var i = 0; i < dates.length; i++) i == 0 ? 61 : 95],
        'temperature_2m_max': [for (final _ in dates) 3.4],
        'temperature_2m_min': [for (final _ in dates) -2.1],
        'precipitation_sum': [for (final _ in dates) 12.0],
        'precipitation_probability_max': [for (final _ in dates) 80],
        'wind_speed_10m_max': [for (final _ in dates) 4.2],
        'wind_gusts_10m_max': [for (final _ in dates) 9.0],
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final today = DateTime(2027, 1, 10);

  group('which days the forecast can cover', () {
    test('trip within 16 days: all of it', () {
      final w = ForecastWindow.of(DateTime(2027, 1, 20), DateTime(2027, 1, 22), today);
      expect(w.from, DateTime(2027, 1, 20));
      expect(w.to, DateTime(2027, 1, 22));
      expect(w.availableFrom, isNull);
      expect(w.isPast, isFalse);
    });

    test('trip too far: says the day the forecast appears', () {
      final w = ForecastWindow.of(DateTime(2027, 5, 1), DateTime(2027, 5, 3), today);
      expect(w.hasDays, isFalse);
      expect(w.availableFrom, DateTime(2027, 4, 16));
      // On that day the start date is the last forecast day.
      final then = ForecastWindow.of(DateTime(2027, 5, 1), null, DateTime(2027, 4, 16));
      expect(then.from, DateTime(2027, 5, 1));
    });

    test('trip partly beyond the range: the near days now, the rest later', () {
      final w = ForecastWindow.of(DateTime(2027, 1, 24), DateTime(2027, 1, 28), today);
      expect(w.from, DateTime(2027, 1, 24));
      expect(w.to, DateTime(2027, 1, 25));
      expect(w.availableFrom, isNotNull);
    });

    test('trip under way: from today; trip over: nothing', () {
      final w = ForecastWindow.of(DateTime(2027, 1, 8), DateTime(2027, 1, 12), today);
      expect(w.from, today);
      expect(ForecastWindow.of(DateTime(2027, 1, 1), DateTime(2027, 1, 3), today).isPast, isTrue);
    });
  });

  group('weather service', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('asks Open-Meteo for the trip days and reads them', () async {
      Uri? asked;
      var calls = 0;
      final s = WeatherService(client: MockClient((req) async {
        asked = req.url;
        calls++;
        return http.Response(jsonEncode(_answer(['2027-01-20', '2027-01-21'])), 200);
      }));
      final f = await s.forecast(const GeoPoint(53.91234567, 27.1), DateTime(2027, 1, 20), DateTime(2027, 1, 21),
          now: DateTime(2027, 1, 10, 12));
      expect(asked!.host, 'api.open-meteo.com');
      expect(asked!.queryParameters['start_date'], '2027-01-20');
      expect(asked!.queryParameters['end_date'], '2027-01-21');
      expect(asked!.queryParameters['latitude'], '53.9123');
      expect(asked!.queryParameters['wind_speed_unit'], 'ms');
      expect(f.days, hasLength(2));
      expect(f.days.first.label, 'дождь');
      expect(f.days.last.warnings, contains('гроза — на воду лучше не выходить'));
      expect(f.days.first.warnings, contains('ночью мороз'));

      // Within the hour the saved forecast is used.
      await s.forecast(const GeoPoint(53.91, 27.1), DateTime(2027, 1, 20), DateTime(2027, 1, 21),
          now: DateTime(2027, 1, 10, 12, 30));
      expect(calls, 1);
    });

    test('without network shows the saved forecast', () async {
      final online = WeatherService(client: MockClient((_) async =>
          http.Response(jsonEncode(_answer(['2027-01-20', '2027-01-21'])), 200)));
      await online.forecast(const GeoPoint(53.9, 27.1), DateTime(2027, 1, 20), DateTime(2027, 1, 21),
          now: DateTime(2027, 1, 10));
      final offline = WeatherService(client: MockClient((_) async => throw http.ClientException('offline')));
      final f = await offline.forecast(const GeoPoint(53.9, 27.1), DateTime(2027, 1, 20), DateTime(2027, 1, 21),
          now: DateTime(2027, 1, 12));
      expect(f.days, hasLength(2));
      await expectLater(
        offline.forecast(const GeoPoint(10, 10), DateTime(2027, 1, 20), DateTime(2027, 1, 21)),
        throwsA(isA<http.ClientException>()),
      );
    });
  });

  testWidgets('far trip shows when the forecast appears', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TripWeather(
          at: const GeoPoint(53.9, 27.1),
          start: DateTime(2027, 5, 1),
          end: DateTime(2027, 5, 3),
          today: today,
          service: WeatherService(client: MockClient((_) async => fail('no request expected'))),
        ),
      ),
    ));
    expect(find.textContaining('Прогноз появится 16.04.2027'), findsOneWidget);
  });
}
