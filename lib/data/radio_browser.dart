import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import 'models/radio_station.dart';
import 'models/radio_country.dart';
import 'storage.dart';

class RadioBrowserService {
  RadioBrowserService({
    Dio? dio,
    StorageService? storage,
    List<Uri>? mirrors,
    this.attemptTimeout = const Duration(seconds: 3),
  }) : _dio = dio ?? Dio(),
       _ownsDio = dio == null,
       _storage = storage ?? StorageService(),
       _customMirrors = mirrors != null,
       _mirrors = List.of(mirrors ?? _defaultMirrors) {
    _dio.options.connectTimeout = attemptTimeout;
  }

  static final _defaultMirrors = [
    Uri.https('de1.api.radio-browser.info'),
    Uri.https('fi1.api.radio-browser.info'),
    Uri.https('nl1.api.radio-browser.info'),
    Uri.https('at1.api.radio-browser.info'),
  ];
  final Dio _dio;
  Dio get dio => _dio;
  final bool _ownsDio;
  final StorageService _storage;
  final bool _customMirrors;
  final List<Uri> _mirrors;
  final Duration attemptTimeout;
  final Set<CancelToken> _requests = {};
  final Map<String, DateTime> _rateLimits = {};
  Future<void>? _initializing;
  Future<void>? _discovery;
  Future<void> _lastMirrorWrite = Future.value();
  bool _disposed = false;

  Uri? _validMirror(String host) {
    final normalized = host.toLowerCase();
    if (!RegExp(r'^[a-z0-9-]+\.api\.radio-browser\.info$')
        .hasMatch(normalized)) {
      return null;
    }
    return Uri.https(normalized);
  }

  Future<void> _initialize() => _initializing ??= _loadMirrors();

  Future<void> _loadMirrors() async {
    if (_customMirrors) return;
    try {
      final cache = await _storage.loadRadioBrowserMirrors();
      for (final host in cache.mirrors.reversed) {
        final mirror = _validMirror(host);
        if (mirror != null) {
          _mirrors.remove(mirror);
          _mirrors.insert(0, mirror);
        }
      }
      final last = cache.last == null ? null : _validMirror(cache.last!);
      if (last != null) {
        _mirrors.remove(last);
        _mirrors.insert(0, last);
      }
      if (cache.updated == null ||
          DateTime.now().difference(cache.updated!) >
              const Duration(hours: 24)) {
        unawaited(refreshServers());
      }
    } catch (error) {
      developer.log(
        'Mirror cache unavailable',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
      if (!_disposed) unawaited(refreshServers());
    }
  }

  Future<Response<String>> _get(Uri uri, CancelToken token) {
    return _dio
        .getUri<String>(
          uri,
          cancelToken: token,
          options: Options(
            responseType: ResponseType.plain,
            sendTimeout: attemptTimeout,
            receiveTimeout: attemptTimeout,
            headers: {
              'Accept': 'application/json',
              if (!kIsWeb) 'User-Agent': 'RadioApp/1.0',
            },
          ),
        )
        .timeout(
          attemptTimeout,
          onTimeout: () {
            token.cancel('Timeout');
            throw TimeoutException('Radio Browser request timed out');
          },
        );
  }

  Future<String> _request(
    List<String> path, {
    Map<String, String>? query,
    int maxAttempts = 3,
    CancelToken? cancelToken,
    void Function(String)? validate,
  }) async {
    await _initialize();
    Object? failure;
    var attempted = 0;
    final visited = <Uri>{};
    var refreshed = false;
    while (attempted < maxAttempts) {
      if (_disposed || (cancelToken?.isCancelled ?? false)) {
        throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.cancel,
        );
      }
      final now = DateTime.now();
      final candidates = _mirrors.where(
        (mirror) =>
            !visited.contains(mirror) &&
            !(_rateLimits[mirror.host]?.isAfter(now) ?? false),
      );
      if (candidates.isEmpty) {
        if (!refreshed && !_customMirrors && maxAttempts > 1) {
          refreshed = true;
          await refreshServers();
          continue;
        }
        break;
      }
      final mirror = candidates.first;
      visited.add(mirror);
      attempted++;
      final token = CancelToken();
      _requests.add(token);
      if (cancelToken != null) {
        cancelToken.whenCancel.then((_) {
          if (_requests.contains(token) && !token.isCancelled) token.cancel();
        });
      }
      try {
        final response = await _get(
          mirror.replace(pathSegments: path, queryParameters: query),
          token,
        );
        validate?.call(response.data ?? '');
        _mirrors.remove(mirror);
        _mirrors.insert(0, mirror);
        if (!_customMirrors && !_disposed) {
          _lastMirrorWrite = _lastMirrorWrite.then((_) => _saveLast(mirror));
        }
        return response.data ?? '';
      } on DioException catch (error) {
        if (_disposed || (cancelToken?.isCancelled ?? false)) rethrow;
        final status = error.response?.statusCode;
        if (status != null && status < 500 && status != 408 && status != 429) {
          rethrow;
        }
        if (status == 429) {
          final retryAt = _retryAfter(
            error.response?.headers.value('retry-after'),
          );
          if (retryAt != null) {
            _rateLimits[mirror.host] = retryAt;
          }
        }
        failure = error;
      } on TimeoutException catch (error) {
        failure = error;
      } finally {
        _requests.remove(token);
      }
      _mirrors.remove(mirror);
      _mirrors.add(mirror);
    }
    if (!_customMirrors && maxAttempts > 1 && !_disposed) {
      unawaited(refreshServers());
    }
    developer.log(
      'Radio Browser mirrors unavailable',
      name: 'radio.catalog',
      error: failure.runtimeType,
    );
    throw DioException(
      requestOptions: RequestOptions(),
      type: DioExceptionType.connectionError,
      error: failure,
    );
  }

  DateTime? _retryAfter(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) {
      return DateTime.now().add(Duration(seconds: seconds.clamp(0, 86400)));
    }
    final match = RegExp(
      r'^[A-Za-z]{3}, (\d{2}) ([A-Za-z]{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
    ).firstMatch(value);
    if (match == null) return null;
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final month = months.indexOf(match[2]!);
    if (month < 0) return null;
    final date = DateTime.utc(
      int.parse(match[3]!),
      month + 1,
      int.parse(match[1]!),
      int.parse(match[4]!),
      int.parse(match[5]!),
      int.parse(match[6]!),
    );
    return date.isAfter(DateTime.now().toUtc()) ? date : null;
  }

  Future<void> _saveLast(Uri mirror) async {
    try {
      await _storage.saveRadioBrowserLastMirror(mirror.host);
    } catch (error) {
      developer.log(
        'Mirror cache write failed',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
    }
  }

  Future<List<RadioStation>> _stations(
    List<String> path,
    Map<String, String> query, {
    CancelToken? cancelToken,
  }) async {
    late List<RadioStation> stations;
    await _request(
      path,
      query: query,
      cancelToken: cancelToken,
      validate: (body) => stations = _parseStations(body),
    );
    return stations;
  }

  List<RadioStation> _parseStations(String body) {
    final records = jsonDecode(body);
    if (records is! List) {
      throw const FormatException('Expected a station list');
    }
    final stations = <String, RadioStation>{};
    for (final record in records.whereType<Map<String, dynamic>>()) {
      try {
        final station = RadioStation.fromJson(record);
        stations.putIfAbsent(station.stationuuid, () => station);
      } on FormatException {
        continue;
      }
    }
    if (records.isNotEmpty && stations.isEmpty) {
      throw const FormatException('Response has no valid stations');
    }
    return stations.values.toList();
  }

  Future<List<RadioStation>> getPopularStations({
    int limit = 50,
    CancelToken? cancelToken,
  }) => _stations(
    ['json', 'stations', 'topvote'],
    {'limit': '$limit'},
    cancelToken: cancelToken,
  );

  Future<List<RadioStation>> getStationsByCountry(
    String code, {
    CancelToken? cancelToken,
  }) => _stations(
    ['json', 'stations', 'bycountrycodeexact', code],
    {'limit': '100', 'order': 'votes', 'reverse': 'true'},
    cancelToken: cancelToken,
  );

  Future<List<RadioCountry>> getCountries() async {
    final body = await _request(['json', 'countries']);
    final data = jsonDecode(body);
    if (data is! List) throw const FormatException('Expected a country list');
    final countries = <String, RadioCountry>{};
    for (final entry in data.whereType<Map<String, dynamic>>()) {
      final rawCode = entry['iso_3166_1'];
      final code = RadioCountry.normalizeCode(
        rawCode is String ? rawCode : null,
      );
      final name = entry['name'];
      if (code != null && name is String && name.trim().isNotEmpty) {
        countries.putIfAbsent(
          code,
          () => RadioCountry(code: code, name: name.trim()),
        );
      }
    }
    return countries.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  }

  Future<RadioStation?> getStationById(
    String id, {
    CancelToken? cancelToken,
  }) async {
    final stations = await _stations(
      ['json', 'stations', 'byuuid', id],
      {},
      cancelToken: cancelToken,
    );
    for (final station in stations) {
      if (station.stationuuid == id) return station;
    }
    return null;
  }

  Future<List<RadioStation>> searchStations({
    String? name,
    String? country,
    String? countryCode,
    String? tag,
    int limit = 50,
    CancelToken? cancelToken,
  }) => _stations(
    ['json', 'stations', 'search'],
    {
      'limit': '$limit',
      if (name != null && name.isNotEmpty) 'name': name,
      if (country != null && country.isNotEmpty) 'country': country,
      if (countryCode != null && countryCode.isNotEmpty)
        'countrycode': countryCode,
      if (tag != null && tag.isNotEmpty) 'tag': tag,
    },
    cancelToken: cancelToken,
  );

  Future<void> registerStationClick(String stationUuid) async {
    try {
      await _request(
        ['json', 'url', stationUuid],
        maxAttempts: 1,
        validate: jsonDecode,
      );
    } on Exception {
      // Playback is independent of analytics.
    }
  }

  Future<void> refreshServers() {
    if (_customMirrors || _disposed) return Future.value();
    return _discovery ??= _discover().whenComplete(() => _discovery = null);
  }

  Future<void> _discover() async {
    final sources = [
      Uri.https('all.api.radio-browser.info'),
      ..._mirrors.take(1),
    ];
    for (final source in sources) {
      if (_disposed) return;
      final token = CancelToken();
      _requests.add(token);
      try {
        final response = await _get(
          source.replace(path: '/json/servers'),
          token,
        );
        final data = jsonDecode(response.data ?? '');
        if (data is! List) continue;
        final discovered = <Uri>{};
        for (final entry in data) {
          if (entry is Map && entry['name'] is String) {
            final mirror = _validMirror(entry['name'] as String);
            if (mirror != null) discovered.add(mirror);
          }
        }
        if (discovered.isEmpty || _disposed) continue;
        for (final mirror in discovered) {
          if (!_mirrors.contains(mirror)) _mirrors.add(mirror);
        }
        await _storage.saveRadioBrowserMirrors(
          discovered.map((e) => e.host).toList(),
          DateTime.now(),
        );
        return;
      } catch (error) {
        developer.log(
          'Mirror discovery failed',
          name: 'radio.catalog',
          error: error.runtimeType,
        );
      } finally {
        _requests.remove(token);
      }
    }
  }

  void dispose() {
    _disposed = true;
    for (final token in _requests.toList()) {
      token.cancel();
    }
    if (_ownsDio) _dio.close(force: true);
  }
}
