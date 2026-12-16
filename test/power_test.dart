import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/power_settings.dart';
import 'package:splav_app/src/trip_stats.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final t0 = DateTime.utc(2027, 1, 10, 10);

  test('syncs on the chosen interval', () {
    const p = PowerSettings(syncEvery: SyncEvery.tenMin);
    expect(p.shouldSync(now: t0, lastSync: null, appOnScreen: false), isTrue);
    expect(p.shouldSync(now: t0.add(const Duration(minutes: 5)), lastSync: t0, appOnScreen: true), isFalse);
    expect(p.shouldSync(now: t0.add(const Duration(seconds: 597)), lastSync: t0, appOnScreen: false), isTrue);
  });

  test('"only when open" never syncs in the background', () {
    const p = PowerSettings(syncEvery: SyncEvery.onlyOpen);
    expect(p.shouldSync(now: t0, lastSync: null, appOnScreen: false), isFalse);
    expect(p.shouldSync(now: t0.add(const Duration(seconds: 31)), lastSync: t0, appOnScreen: true), isTrue);
  });

  test('settings survive a restart', () async {
    SharedPreferences.setMockInitialValues({});
    expect((await PowerSettings.load()).keepScreenOn, isTrue);
    await const PowerSettings(
      keepScreenOn: false,
      gpsInBackground: false,
      preciseGps: false,
      syncEvery: SyncEvery.fifteenMin,
    ).save();
    final p = await PowerSettings.load();
    expect(p.keepScreenOn, isFalse);
    expect(p.gpsInBackground, isFalse);
    expect(p.distanceFilterM, 50);
    expect(p.syncEvery, SyncEvery.fifteenMin);
  });

  test('an hour in the pocket at paddling speed counts as moving', () {
    final d = movingPart(
      fromAlongM: 0,
      fromAt: t0,
      toAlongM: 4000,
      toAt: t0.add(const Duration(hours: 1)),
    );
    expect(d, const Duration(hours: 1));
  });
}
