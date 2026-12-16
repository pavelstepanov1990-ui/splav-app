import 'package:shared_preferences/shared_preferences.dart';

/// How often this phone talks to the group server.
enum SyncEvery {
  halfMinute('каждые 30 с', Duration(seconds: 30)),
  fiveMin('5 мин', Duration(minutes: 5)),
  tenMin('10 мин', Duration(minutes: 10)),
  fifteenMin('15 мин', Duration(minutes: 15)),
  onlyOpen('только когда открываю', null);

  const SyncEvery(this.label, this.interval);
  final String label;

  /// Null: only while the app is on screen.
  final Duration? interval;
}

/// Battery choices for the trip. Defaults are the most accurate ones.
class PowerSettings {
  const PowerSettings({
    this.keepScreenOn = true,
    this.gpsInBackground = true,
    this.preciseGps = true,
    this.syncEvery = SyncEvery.halfMinute,
  });

  /// Keep the screen on in the navigator (uses the most battery).
  final bool keepScreenOn;

  /// Keep GPS on with the screen off or another app open, so km and moving
  /// time keep counting. Off: GPS works only while the app is on screen.
  final bool gpsInBackground;

  /// A GPS point every 10 m. Off: every 50 m, a little less battery.
  final bool preciseGps;

  final SyncEvery syncEvery;

  /// Metres between GPS points.
  int get distanceFilterM => preciseGps ? 10 : 50;

  PowerSettings copyWith({
    bool? keepScreenOn,
    bool? gpsInBackground,
    bool? preciseGps,
    SyncEvery? syncEvery,
  }) =>
      PowerSettings(
        keepScreenOn: keepScreenOn ?? this.keepScreenOn,
        gpsInBackground: gpsInBackground ?? this.gpsInBackground,
        preciseGps: preciseGps ?? this.preciseGps,
        syncEvery: syncEvery ?? this.syncEvery,
      );

  /// Whether to talk to the group server now.
  bool shouldSync({required DateTime now, required DateTime? lastSync, required bool appOnScreen}) {
    final every = syncEvery.interval;
    if (every == null) {
      if (!appOnScreen) return false;
      return lastSync == null || now.difference(lastSync) >= SyncEvery.halfMinute.interval!;
    }
    // A little slack so a 30 s timer does not skip a whole round.
    return lastSync == null || now.difference(lastSync) >= every - const Duration(seconds: 5);
  }

  static const _k = 'power_';

  static Future<PowerSettings> load() async {
    final p = await SharedPreferences.getInstance();
    return PowerSettings(
      keepScreenOn: p.getBool('${_k}screen') ?? true,
      gpsInBackground: p.getBool('${_k}bg_gps') ?? true,
      preciseGps: p.getBool('${_k}precise') ?? true,
      syncEvery: SyncEvery.values.where((e) => e.name == p.getString('${_k}sync')).firstOrNull ??
          SyncEvery.halfMinute,
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('${_k}screen', keepScreenOn);
    await p.setBool('${_k}bg_gps', gpsInBackground);
    await p.setBool('${_k}precise', preciseGps);
    await p.setString('${_k}sync', syncEvery.name);
  }
}
