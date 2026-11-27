import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final station = RadioStation(
    stationuuid: 'station-id',
    name: 'Radio',
    url: 'https://example.test/radio',
  );

  test(
    'migrates legacy IDs and preserves unresolved IDs across edits',
    () async {
      SharedPreferences.setMockInitialValues({
        'favorite_stations': '["station-id","3"]',
      });
      final storage = StorageService();
      expect(await storage.loadFavoriteStations(), isEmpty);
      expect(
        (await storage.resolveFavorites([station])).single.stationuuid,
        'station-id',
      );
      await storage.toggleFavorite(station);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('favorite_stations'), '["station-id","3"]');
      expect(prefs.getStringList('favorite_stations_v2'), [jsonEncode('3')]);
      expect(await StorageService().loadFavoriteStations(), isEmpty);
    },
  );

  test('keeps valid favorite cards beside a corrupt legacy entry', () async {
    final valid = jsonEncode(station.toJson());
    SharedPreferences.setMockInitialValues({
      'favorite_stations': [valid, '{'],
    });
    final storage = StorageService();
    expect(
      (await storage.loadFavoriteStations()).single.stationuuid,
      'station-id',
    );
    expect(
      (await StorageService().loadFavoriteStations()).single.stationuuid,
      'station-id',
    );
  });

  test(
    'fresh cards update favorites in place and skip identical writes',
    () async {
      final old = RadioStation(
        stationuuid: station.stationuuid,
        name: station.name,
        url: station.url,
        favicon: 'https://example.test/logo.png',
        bitrate: 128,
      );
      final other = RadioStation(
        stationuuid: 'other',
        name: 'Other',
        url: 'https://example.test/other',
      );
      const key = 'favorite_stations_v2';
      SharedPreferences.setMockInitialValues({
        key: [jsonEncode(other.toJson()), jsonEncode(old.toJson())],
      });
      final fresh = RadioStation(
        stationuuid: station.stationuuid,
        name: 'Updated radio',
        url: 'https://example.test/new',
      );
      final storage = StorageService();
      final updated = await storage.resolveFavorites([
        fresh,
      ], refreshExisting: true);
      expect(updated.map((card) => card.stationuuid), [
        'other',
        station.stationuuid,
      ]);
      expect(updated.first.toJson(), other.toJson());
      expect(updated.last.url, fresh.url);
      expect(updated.last.name, fresh.name);
      expect(updated.last.favicon, old.favicon);
      expect(updated.last.bitrate, old.bitrate);

      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final reloaded = await StorageService().loadFavoriteStations();
      expect(reloaded.last.toJson(), updated.last.toJson());
      final raw = prefs.getStringList(key)!.map((card) => ' $card ').toList();
      await prefs.setStringList(key, raw);
      await storage.resolveFavorites([fresh], refreshExisting: true);
      await storage.resolveFavorites([old]);
      expect(prefs.getStringList(key), raw);
    },
  );
}
