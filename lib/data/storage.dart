import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models/radio_station.dart';
import 'models/radio_country.dart';

class StorageService {
  static const _legacyKey = 'favorite_stations';
  static const _favoritesKey = 'favorite_stations_v2';

  Future<DateTime?> loadMissingPlaylistUntil(String code) async {
    final prefs = await SharedPreferences.getInstance();
    final timestamp = prefs.getInt('github_playlist_missing_$code');
    return timestamp == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(timestamp);
  }

  Future<void> saveMissingPlaylistUntil(String code, DateTime until) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'github_playlist_missing_$code',
      until.millisecondsSinceEpoch,
    );
  }

  Future<void> clearMissingPlaylist(String code) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('github_playlist_missing_$code');
  }

  Future<({String data, DateTime updated})?> loadPlaylistCache(
    String code,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('github_playlist_$code');
    if (raw == null) return null;
    try {
      final value = jsonDecode(raw);
      if (value is! Map ||
          value['version'] != 1 ||
          value['data'] is! String ||
          value['updated'] is! int) {
        return null;
      }
      final index = prefs.getStringList('github_playlist_index') ?? <String>[];
      final key = 'github_playlist_$code';
      index.remove(key);
      index.insert(0, key);
      try {
        await prefs.setStringList('github_playlist_index', index);
      } catch (_) {}
      return (
        data: value['data'] as String,
        updated: DateTime.fromMillisecondsSinceEpoch(value['updated'] as int),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> savePlaylistCache(String code, String data) async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'github_playlist_$code';
    final index = prefs.getStringList('github_playlist_index') ?? <String>[];
    if (!await prefs.setString(
      key,
      jsonEncode({
        'version': 1,
        'updated': DateTime.now().millisecondsSinceEpoch,
        'data': data,
      }),
    )) {
      return;
    }
    index.remove(key);
    index.insert(0, key);
    while (index.length > 4) {
      await prefs.remove(index.removeLast());
    }
    await prefs.setStringList('github_playlist_index', index);
  }

  Future<String?> loadCountryCode() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('catalog_country_code');
  }

  Future<void> saveCountryCode(String code) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('catalog_country_code', code)) {
      throw StateError('Could not save country');
    }
  }

  Future<List<RadioCountry>> loadCountries() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final data = jsonDecode(prefs.getString('radio_countries') ?? '');
      if (data is! Map || data['version'] != 1 || data['countries'] is! List) {
        return [];
      }
      final result = <RadioCountry>[];
      for (final entry in data['countries'] as List) {
        if (entry is! Map ||
            entry['code'] is! String ||
            entry['name'] is! String) {
          continue;
        }
        final code = RadioCountry.normalizeCode(entry['code'] as String);
        final name = (entry['name'] as String).trim();
        if (code != null && name.isNotEmpty) {
          result.add(RadioCountry(code: code, name: name));
        }
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  Future<void> saveCountries(List<RadioCountry> countries) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'radio_countries',
      jsonEncode({
        'version': 1,
        'updated': DateTime.now().millisecondsSinceEpoch,
        'countries': countries
            .map((country) => {'code': country.code, 'name': country.name})
            .toList(),
      }),
    );
  }

  Future<List<RadioStation>?> loadStationCache(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('station_cache_$key');
    if (raw == null) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map || data['version'] != 1 || data['stations'] is! List) {
        return null;
      }
      final records = data['stations'] as List;
      final stations = records
          .map(
            (entry) =>
                RadioStation.fromJson(Map<String, dynamic>.from(entry as Map)),
          )
          .toList();
      final type = key.startsWith('search_') ? 'search' : 'catalog';
      final indexKey = 'station_cache_index_$type';
      final index = prefs.getStringList(indexKey) ?? <String>[];
      final cacheKey = 'station_cache_$key';
      index.remove(cacheKey);
      index.insert(0, cacheKey);
      try {
        await prefs.setStringList(indexKey, index);
      } catch (_) {}
      return stations;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveStationCache(
    String type,
    String key,
    List<RadioStation> stations,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final cacheKey = 'station_cache_$key';
    final indexKey = 'station_cache_index_$type';
    final index = prefs.getStringList(indexKey) ?? <String>[];
    if (!await prefs.setString(
      cacheKey,
      jsonEncode({
        'version': 1,
        'updated': DateTime.now().millisecondsSinceEpoch,
        'stations': stations.map((station) => station.toJson()).toList(),
      }),
    )) {
      return;
    }
    index.remove(cacheKey);
    index.insert(0, cacheKey);
    while (index.length > 8) {
      await prefs.remove(index.removeLast());
    }
    await prefs.setStringList(indexKey, index);
  }

  Future<({List<String> mirrors, String? last, DateTime? updated})>
  loadRadioBrowserMirrors() async {
    final prefs = await SharedPreferences.getInstance();
    final timestamp = prefs.getInt('radio_browser_mirrors_updated');
    return (
      mirrors: prefs.getStringList('radio_browser_mirrors') ?? [],
      last: prefs.getString('radio_browser_last_mirror'),
      updated: timestamp == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestamp),
    );
  }

  Future<void> saveRadioBrowserLastMirror(String host) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('radio_browser_last_mirror', host);
  }

  Future<void> saveRadioBrowserMirrors(
    List<String> hosts,
    DateTime updated,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    if (await prefs.setStringList('radio_browser_mirrors', hosts)) {
      await prefs.setInt(
        'radio_browser_mirrors_updated',
        updated.millisecondsSinceEpoch,
      );
    }
  }

  Future<List<RadioStation>> loadFavoriteStations() async {
    final prefs = await SharedPreferences.getInstance();
    return (await _read(prefs)).values.whereType<RadioStation>().toList();
  }

  Future<List<String>> loadUnresolvedFavoriteIds() async {
    final prefs = await SharedPreferences.getInstance();
    final entries = await _read(prefs);
    return entries.entries
        .where((entry) => entry.value == null)
        .map((entry) => entry.key)
        .toList();
  }

  Future<List<RadioStation>> resolveFavorites(
    Iterable<RadioStation> candidates, {
    bool refreshExisting = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final favorites = await _read(prefs);
    var changed = false;
    for (final station in candidates) {
      final id = station.stationuuid;
      if (!favorites.containsKey(id)) continue;
      final saved = favorites[id];
      if (saved == null) {
        favorites[id] = station;
        changed = true;
      } else if (refreshExisting) {
        final previous = saved.toJson();
        final incoming = station.toJson();
        incoming.removeWhere((key, value) => value == '' || value == 0);
        final merged = {...previous, ...incoming};
        if (!mapEquals(previous, merged)) {
          favorites[id] = RadioStation.fromJson(merged);
          changed = true;
        }
      }
    }
    if (changed) await _write(prefs, favorites);
    return favorites.values.whereType<RadioStation>().toList();
  }

  Future<List<RadioStation>> toggleFavorite(RadioStation station) async {
    final prefs = await SharedPreferences.getInstance();
    final stored = await _read(prefs);
    final id = station.stationuuid;
    if (stored[id] == null) {
      stored[id] = station;
    } else {
      stored.remove(id);
    }
    await _write(prefs, stored);
    return stored.values.whereType<RadioStation>().toList();
  }

  Future<Map<String, RadioStation?>> _read(SharedPreferences prefs) async {
    final current = prefs.getStringList(_favoritesKey);
    final legacy = current == null ? prefs.get(_legacyKey) : null;
    final decoded = legacy is String ? _decode(legacy) : null;
    final entries = current ?? (legacy is List<String> ? legacy : []);
    final favorites = <String, RadioStation?>{
      if (decoded is List)
        for (final id in decoded.whereType<String>())
          if (id.isNotEmpty) id: null,
    };
    for (final entry in entries) {
      final value = _decode(entry);
      if (value is String && value.isNotEmpty) {
        favorites.putIfAbsent(value, () => null);
      } else if (value is Map<String, dynamic>) {
        try {
          final station = RadioStation.fromJson(value);
          if (station.stationuuid.isNotEmpty) {
            favorites[station.stationuuid] = station;
          }
        } on FormatException {
          // Other entries are still recoverable.
        }
      }
    }
    if (legacy != null) await _write(prefs, favorites, verify: true);
    return favorites;
  }

  Object? _decode(String value) {
    try {
      return jsonDecode(value);
    } on FormatException {
      return null;
    }
  }

  Future<void> _write(
    SharedPreferences prefs,
    Map<String, RadioStation?> favorites, {
    bool verify = false,
  }) async {
    final entries = [
      for (final entry in favorites.entries)
        jsonEncode(entry.value?.toJson() ?? entry.key),
    ];
    try {
      if (!await prefs.setStringList(_favoritesKey, entries)) {
        throw StateError('Could not save favorites');
      }
      if (verify) {
        await prefs.reload();
        final saved = prefs.getStringList(_favoritesKey);
        if (saved == null ||
            saved.length != entries.length ||
            !Iterable<int>.generate(entries.length)
                .every((i) => saved[i] == entries[i])) {
          throw StateError('Could not verify migrated favorites');
        }
      }
    } catch (_) {
      await prefs.reload();
      rethrow;
    }
  }
}
