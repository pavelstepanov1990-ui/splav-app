import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/trip_stats.dart';

void main() {
  group('trip stats', () {
    final start = DateTime.utc(2027, 1, 10, 10);

    test('average speed waits for enough data', () {
      expect(
        averageSpeedKmh(
            alongAtStartM: 0, alongNowM: 500, startedAt: start, now: start.add(const Duration(minutes: 2))),
        isNull,
      );
      expect(
        averageSpeedKmh(
            alongAtStartM: 0, alongNowM: 100, startedAt: start, now: start.add(const Duration(minutes: 30))),
        isNull,
      );
    });

    test('average speed counts from the start point', () {
      final v = averageSpeedKmh(
        alongAtStartM: 1000,
        alongNowM: 7000,
        startedAt: start,
        now: start.add(const Duration(hours: 2)),
      );
      expect(v, closeTo(3.0, 1e-9));
    });

    test('time for distance', () {
      expect(timeFor(12000, 4), const Duration(hours: 3));
      expect(timeFor(1000, 0), Duration.zero);
    });

    test('estimated remaining moves on from the last report', () {
      final m = MemberStatus(
        memberId: 'a',
        name: 'Вася',
        remainingM: 10000,
        avgSpeedKmh: 4,
        positionAt: start,
      );
      expect(estimatedRemainingM(m, start.add(const Duration(minutes: 30))), closeTo(8000, 1e-6));
      // Never below zero.
      expect(estimatedRemainingM(m, start.add(const Duration(minutes: 150))), 10000); // too old: as reported
      expect(estimatedRemainingM(m, start.add(const Duration(minutes: 119))), greaterThanOrEqualTo(0));
    });

    test('formatting', () {
      expect(formatElapsed(const Duration(minutes: 45)), '45 мин');
      expect(formatElapsed(const Duration(hours: 2, minutes: 5)), '2 ч 05 мин');
      expect(formatAgo(const Duration(seconds: 20)), 'только что');
      expect(formatAgo(const Duration(minutes: 7)), '7 мин назад');
    });

    test('member summary', () {
      const notStarted = MemberStatus(memberId: 'b', name: 'Петя');
      expect(memberSummary(notStarted, start, 4), 'ещё не стартовал');
      final m = MemberStatus(memberId: 'a', name: 'Вася', remainingM: 8000, avgSpeedKmh: 4, positionAt: start);
      expect(memberSummary(m, start, 4), startsWith('осталось 8,0 км · 4,0 км/ч · финиш ≈ '));
    });
  });

  group('group status json', () {
    test('round trip through phone storage', () {
      final s = GroupStatus.fromJson({
        'code': 'ABC234',
        'name': 'Ислочь',
        'leader_id': 'L1',
        'route_version': 2,
        'members': [
          {'member_id': 'L1', 'name': 'Паша', 'lat': null, 'lon': null},
          {
            'member_id': 'M2',
            'name': 'Вася',
            'lat': 53.9,
            'lon': 26.9,
            'along_m': 1000,
            'remaining_m': 9000,
            'avg_speed_kmh': 4.2,
            'started_at': '2027-01-10T09:00:00+00:00',
            'position_at': '2027-01-10T10:00:00.123+00:00',
          },
        ],
      }, fetchedAt: DateTime.utc(2027, 1, 10, 10, 1));
      final again = GroupStatus.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(again.code, 'ABC234');
      expect(again.routeVersion, 2);
      expect(again.fetchedAt, DateTime.utc(2027, 1, 10, 10, 1));
      expect(again.members, hasLength(2));
      expect(again.members[0].position, isNull);
      expect(again.members[1].position!.lat, 53.9);
      expect(again.members[1].remainingM, 9000);
      expect(again.members[1].positionAt, DateTime.utc(2027, 1, 10, 10, 0, 0, 123));
    });
  });

  group('group api', () {
    test('calls Supabase functions with the key', () async {
      late http.Request seen;
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'sb_publishable_abc',
        client: MockClient((req) async {
          seen = req;
          return http.Response('"QWE789"', 200);
        }),
      );
      final code = await api.createGroup(
        name: 'Ислочь',
        memberId: 'L1',
        token: 't',
        memberName: 'Паша',
        route: {'line': []},
      );
      expect(code, 'QWE789');
      expect(seen.url.toString(), 'https://x.supabase.co/rest/v1/rpc/trip_create_group');
      expect(seen.headers['apikey'], 'sb_publishable_abc');
      expect(seen.headers.containsKey('Authorization'), isFalse);
      final body = jsonDecode(seen.body) as Map<String, dynamic>;
      expect(body['p_member_name'], 'Паша');
    });

    test('sends a position report', () async {
      late Map<String, dynamic> body;
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'eyJlegacy',
        client: MockClient((req) async {
          expect(req.headers['Authorization'], 'Bearer eyJlegacy');
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response('', 204);
        }),
      );
      await api.report(
        'ABC234',
        'M2',
        'tok',
        PositionReport(
          position: const GeoPoint(53.9, 26.9),
          accuracyM: 5,
          alongM: 1000,
          remainingM: 9000,
          avgSpeedKmh: null,
          startedAt: DateTime.utc(2027, 1, 10, 9),
          positionAt: DateTime.utc(2027, 1, 10, 10),
        ),
      );
      expect(body['p_lat'], 53.9);
      expect(body['p_avg_speed_kmh'], isNull);
      expect(body['p_position_at'], '2027-01-10T10:00:00.000Z');
    });

    test('explains a wrong code in Russian', () async {
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((_) async => http.Response('{"message":"group not found"}', 404)),
      );
      expect(
        () => api.joinGroup(code: 'ZZZ', memberId: 'a', token: 't', memberName: 'x'),
        throwsA(isA<GroupException>().having((e) => e.message, 'message', 'Группа с таким кодом не найдена')),
      );
    });

    test('is off until configured', () {
      expect(GroupApi(url: '', key: '').isConfigured, isFalse);
    });
  });
}
