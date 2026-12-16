import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/group_store.dart';

Membership _g(String code, {DateTime? date, bool finished = false}) =>
    Membership(code: code, name: 'Сплав $code', leaderId: 'L1', routeVersion: 1, tripDate: date, finished: finished);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('many groups on one phone', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('keeps every group and which one is open', () async {
      final store = GroupStore();
      await store.saveMembership(_g('AAA111'));
      await store.saveMembership(_g('BBB222', date: DateTime(2027, 1, 20)));
      expect(await store.groups(), hasLength(2));
      expect(await store.membership(), isNull);

      await store.setActive('BBB222');
      expect((await store.membership())!.code, 'BBB222');
      expect((await store.membership())!.tripDate, DateTime(2027, 1, 20));

      await store.saveMembership(_g('BBB222').copyWith(finished: true));
      expect(await store.groups(), hasLength(2));
      expect((await store.membership())!.finished, isTrue);

      await store.leaveGroup('BBB222');
      expect(await store.membership(), isNull);
      expect((await store.groups()).single.code, 'AAA111');
    });

    test('moves the single group of the old version into the list and keeps it open', () async {
      SharedPreferences.setMockInitialValues({
        'group_membership_v1': jsonEncode({
          'code': 'OLD123',
          'name': 'Нарочанка',
          'leader_id': 'L1',
          'route_version': 2,
        }),
      });
      final store = GroupStore();
      final open = await store.membership();
      expect(open!.code, 'OLD123');
      expect(open.routeVersion, 2);
      expect(open.routeId, 'group-OLD123');
      expect(await store.groups(), hasLength(1));
    });

    test('sorts: upcoming by date, then no date, then finished', () {
      final sorted = sortGroups([
        _g('FIN', date: DateTime(2027, 1, 1), finished: true),
        _g('NODATE'),
        _g('LATE', date: DateTime(2027, 2, 1)),
        _g('SOON', date: DateTime(2027, 1, 15)),
      ]);
      expect(sorted.map((g) => g.code), ['SOON', 'LATE', 'NODATE', 'FIN']);
    });

    test('reads server rows', () {
      final m = Membership.fromJson({
        'code': 'S2Z869',
        'name': 'Вилия',
        'leader_id': 'L1',
        'route_version': 3,
        'trip_date': '2027-01-20',
        'finished_at': '2027-01-20T15:00:00+00:00',
        'members': 4,
      });
      expect(m.tripDate, DateTime(2027, 1, 20));
      expect(m.finished, isTrue);
      expect(m.memberCount, 4);
      expect(formatDate(m.tripDate!), '20.01.2027');
      expect(m.tripEndDate, isNull);
    });

    test('trip of several days', () {
      final m = Membership.fromJson({
        'code': 'A',
        'name': 'x',
        'leader_id': 'L1',
        'trip_date': '2027-01-20',
        'trip_end_date': '2027-01-22',
      });
      expect(m.tripEndDate, DateTime(2027, 1, 22));
      final again = Membership.fromJson(jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>);
      expect(again.tripEndDate, DateTime(2027, 1, 22));
      // A new start brings its own end; other changes keep the dates.
      expect(m.copyWith(finished: true).tripEndDate, DateTime(2027, 1, 22));
      expect(m.copyWith(tripDate: DateTime(2027, 2, 1)).tripEndDate, isNull);
      expect(m.copyWith(clearDate: true).tripEndDate, isNull);
    });

    test('date range text', () {
      expect(formatTripDates(DateTime(2027, 1, 20), null), '20.01.2027');
      expect(formatTripDates(DateTime(2027, 1, 20), DateTime(2027, 1, 20)), '20.01.2027');
      expect(formatTripDates(DateTime(2027, 1, 20), DateTime(2027, 1, 22)), '20–22.01.2027');
      expect(formatTripDates(DateTime(2027, 1, 30), DateTime(2027, 2, 2)), '30.01–02.02.2027');
      expect(formatTripDates(DateTime(2026, 12, 30), DateTime(2027, 1, 2)), '30.12.2026–02.01.2027');
    });
  });

  group('group api for many groups', () {
    test('creates a group with a date and edits it', () async {
      final calls = <String, Map<String, dynamic>>{};
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'sb_publishable_abc',
        client: MockClient((req) async {
          calls[req.url.pathSegments.last] = jsonDecode(req.body) as Map<String, dynamic>;
          if (req.url.path.endsWith('trip_create_group')) return http.Response('"NEW234"', 200);
          if (req.url.path.endsWith('trip_my_groups')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {'code': 'NEW234', 'name': 'Вилия', 'leader_id': 'L1', 'trip_date': '2027-01-20', 'members': 1},
                ]),
              ),
              200,
            );
          }
          return http.Response('', 204);
        }),
      );
      await api.createGroup(
        name: 'Вилия',
        memberId: 'L1',
        token: 't',
        memberName: 'Паша',
        route: {'line': []},
        tripDate: DateTime(2027, 1, 20),
        tripEndDate: DateTime(2027, 1, 22),
      );
      expect(calls['trip_create_group']!['p_trip_date'], '2027-01-20');
      expect(calls['trip_create_group']!['p_trip_end_date'], '2027-01-22');

      final rows = await api.myGroups('L1', 't');
      expect(Membership.fromJson(rows.single).tripDate, DateTime(2027, 1, 20));

      await api.updateGroup('NEW234', 'L1', 't', finished: true);
      expect(calls['trip_update_group']!['p_finished'], isTrue);
      expect(calls['trip_update_group']!['p_trip_date'], isNull);
      expect(calls['trip_update_group']!.containsKey('p_trip_end_date'), isFalse);
    });

    test('a group without a date sends no date, so old servers still work', () async {
      late Map<String, dynamic> body;
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((req) async {
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response('"ABC234"', 200);
        }),
      );
      await api.createGroup(name: 'x', memberId: 'L1', token: 't', memberName: 'П', route: {});
      expect(body.containsKey('p_trip_date'), isFalse);
      expect(body.containsKey('p_trip_end_date'), isFalse);
    });

    test('asks to run the migration when the server lacks it', () async {
      final api = GroupApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient(
          (_) async => http.Response(
            '{"message":"Could not find the function public.trip_my_groups(p_member_id, p_token)"}',
            404,
          ),
        ),
      );
      expect(
        () => api.myGroups('L1', 't'),
        throwsA(isA<GroupException>().having((e) => e.message, 'message', contains('groups_v2.sql'))),
      );
    });
  });
}
