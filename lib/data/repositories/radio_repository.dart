import 'dart:async';
import 'dart:developer' as developer;
import 'dart:convert';

import 'package:dio/dio.dart';

import '../models/radio_station.dart';
import '../models/radio_country.dart';
import '../radio_browser.dart';
import '../radio_player.dart';
import '../storage.dart';
import '../github_playlist.dart';
import '../models/stream_candidate.dart';

abstract class RadioRepository {
  Future<void> initialize();
  void dispose();
  Future<List<RadioStation>> getRadioStations();
  Future<List<RadioStation>> searchStations(String query);
  Future<void> playStation(RadioStation station);
  Future<void> stopStation();
  Future<void> pauseStation(String stationId);
  Future<void> resumeStation(String stationId);
  Future<void> refreshServers();
  Stream<String?> get currentStationStream;
  String? get currentStationId;
}

abstract class CancelableSearch {
  void cancelSearch();
}

abstract class CountryCatalog {
  void setCountryCode(String code);
  Future<List<RadioCountry>> getCountries();
  Future<RadioStation?> getStationById(String id);
}

abstract class CacheStatus {
  bool get catalogFromCache;
  bool get searchFromCache;
}

enum StationSource { network, cache, fallback, unknown }

typedef StationResult = ({List<RadioStation> stations, StationSource source});

abstract class StationCatalogResults {
  Future<StationResult> getRadioStationsResult();
  Future<StationResult> searchStationsResult(String query);
}

abstract class PlaybackUpdates {
  RadioPlayback get playback;
  Stream<RadioPlayback> get playbackStream;
}

abstract class PlaybackErrors {
  Stream<PlaybackFailure> get playbackFailureStream;
}

class RadioRepositoryImpl
    implements
        RadioRepository,
        CancelableSearch,
        CountryCatalog,
        CacheStatus,
        StationCatalogResults,
        PlaybackUpdates,
        PlaybackErrors {
  RadioRepositoryImpl({
    RadioBrowserService? browserService,
    AudioPlayerService? audioService,
    StorageService? storage,
    GithubPlaylist? playlistService,
  }) : _browserService = browserService ?? RadioBrowserService(),
       _audioService = audioService ?? AudioPlayerService(),
       _storage = storage ?? StorageService(),
       _playlists = playlistService;

  final RadioBrowserService _browserService;
  final AudioPlayerService _audioService;
  final StorageService _storage;
  Future<void> _cacheWrites = Future.value();
  CancelToken? _searchToken;
  CancelToken? _catalogToken;
  CancelToken? _playlistToken;
  GithubPlaylist? _playlists;
  int _countryGeneration = 0;
  bool _disposed = false;
  final Map<String, List<PlaylistEntry>> _playlistEntries = {};
  final Map<String, RadioStation> _knownStations = {};
  String _countryCode = 'RU';
  @override
  bool catalogFromCache = false;
  @override
  bool searchFromCache = false;

  @override
  void setCountryCode(String code) {
    _countryCode = code;
    _catalogToken?.cancel();
    cancelSearch();
    _playlistToken?.cancel();
    _knownStations.clear();
    final generation = ++_countryGeneration;
    final token = CancelToken();
    _playlistToken = token;
    unawaited(_loadPlaylist(code, generation, token));
  }

  Future<void> _loadPlaylist(
    String code,
    int generation,
    CancelToken token,
  ) async {
    try {
      final service = _playlists ??= GithubPlaylist(
        dio: _browserService.dio,
        storage: _storage,
      );
      final entries = await service.load(code, cancelToken: token);
      if (_disposed || token.isCancelled || generation != _countryGeneration) {
        return;
      }
      _playlistEntries.remove(code);
      _playlistEntries[code] = entries;
      while (_playlistEntries.length > 4) {
        _playlistEntries.remove(_playlistEntries.keys.first);
      }
      final ids = entries
          .map((entry) => entry.stationId)
          .whereType<String>()
          .toSet();
      List<String> unresolved = [];
      try {
        unresolved = await _storage.loadUnresolvedFavoriteIds();
      } catch (_) {}
      final ordered = <String>{...unresolved.where(ids.contains), ...ids};
      var lookups = 0;
      for (final id in ordered) {
        if (_knownStations.containsKey(id)) continue;
        if (lookups++ >= 5 ||
            _disposed ||
            token.isCancelled ||
            generation != _countryGeneration) {
          break;
        }
        try {
          final station = await _browserService.getStationById(
            id,
            cancelToken: token,
          );
          if (_disposed ||
              token.isCancelled ||
              generation != _countryGeneration) {
            return;
          }
          if (station != null &&
              (station.countrycode.isEmpty ||
                  station.countrycode.toUpperCase() == code)) {
            _knownStations[id] = station;
          }
        } catch (_) {}
      }
    } catch (error) {
      developer.log(
        'Playlist unavailable',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
    }
  }

  List<StreamCandidate> candidatesForStation(RadioStation station) {
    final code = station.countrycode.isEmpty
        ? _countryCode
        : station.countrycode.toUpperCase();
    final entries = _playlistEntries[code] ?? const <PlaylistEntry>[];
    final result = <StreamCandidate>[];
    final seen = <String>{};
    final stationId = station.stationuuid.toLowerCase();
    for (final entry in entries) {
      final matchedId = entry.stationId == stationId;
      final sameUrl =
          entry.stationId == null &&
          _normalizedUrl(entry.url) == _normalizedUrl(station.url) &&
          _knownStations.values
                  .where(
                    (other) =>
                        _normalizedUrl(other.url) ==
                        _normalizedUrl(station.url),
                  )
                  .length ==
              1;
      if ((matchedId || sameUrl) && seen.add(_normalizedUrl(entry.url))) {
        result.add(StreamCandidate(url: entry.url, source: 'github'));
      }
    }
    if (seen.add(_normalizedUrl(station.url))) {
      result.add(StreamCandidate(url: station.url, source: 'radio_browser'));
    }
    return result;
  }

  String _normalizedUrl(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null) return value;
    return uri
        .replace(scheme: uri.scheme.toLowerCase(), host: uri.host.toLowerCase())
        .toString();
  }

  @override
  Future<List<RadioCountry>> getCountries() => _browserService.getCountries();

  @override
  Future<RadioStation?> getStationById(String id) =>
      _browserService.getStationById(id);

  @override
  Stream<String?> get currentStationStream =>
      _audioService.currentStationStream;

  @override
  Stream<PlaybackFailure> get playbackFailureStream =>
      _audioService.playbackFailureStream;

  @override
  String? get currentStationId => _audioService.currentStationId;

  @override
  RadioPlayback get playback => _audioService.playback;

  @override
  Stream<RadioPlayback> get playbackStream => _audioService.playbackStream;

  @override
  Future<void> initialize() async {
    unawaited(_loadFavoritePlaylistCaches());
  }

  Future<void> _loadFavoritePlaylistCaches() async {
    try {
      final favorites = await _storage.loadFavoriteStations();
      final service = _playlists ??= GithubPlaylist(
        dio: _browserService.dio,
        storage: _storage,
      );
      final countries = favorites
          .map((station) => station.countrycode.toUpperCase())
          .where((code) => RegExp(r'^[A-Z]{2}$').hasMatch(code))
          .toSet();
      for (final code in countries.take(4)) {
        if (_disposed) return;
        final cache = await service.readCache(code);
        if (_disposed) return;
        if (cache != null && !_playlistEntries.containsKey(code)) {
          if (_playlistEntries.length >= 4) break;
          _playlistEntries[code] = cache.entries;
          for (final station in favorites.where(
            (station) => station.countrycode.toUpperCase() == code,
          )) {
            _knownStations.putIfAbsent(station.stationuuid, () => station);
          }
        }
      }
    } catch (error) {
      developer.log(
        'Favorite playlist cache unavailable',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
    }
  }

  @override
  Future<List<RadioStation>> getRadioStations() async =>
      (await getRadioStationsResult()).stations;

  @override
  Future<StationResult> getRadioStationsResult() async {
    final code = _countryCode;
    final token = CancelToken();
    _catalogToken = token;
    try {
      final stations = await _browserService.getStationsByCountry(
        code,
        cancelToken: token,
      );
      final result = stations
          .where(
            (station) =>
                station.countrycode.isEmpty ||
                station.countrycode.toUpperCase() == code,
          )
          .toList();
      if (!token.isCancelled && code == _countryCode) {
        for (final station in result) {
          _knownStations[station.stationuuid] = station;
        }
      }
      if (!token.isCancelled) catalogFromCache = false;
      _saveCache('catalog', 'catalog_$code', result, token);
      return (stations: result, source: StationSource.network);
    } on DioException catch (error) {
      if (error.type == DioExceptionType.cancel) rethrow;
      final status = error.response?.statusCode;
      if (status != null && status < 500 && status != 408 && status != 429) {
        rethrow;
      }
      developer.log(
        'Using fallback stations',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
      List<RadioStation>? cached;
      try {
        cached = await _storage.loadStationCache('catalog_$code');
      } catch (_) {}
      if (token.isCancelled) {
        throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.cancel,
        );
      }
      if (cached != null) {
        catalogFromCache = true;
        return (stations: cached, source: StationSource.cache);
      }
      catalogFromCache = false;
      final fallback = _getFallbackStations()
          .where((station) => station.countrycode == code)
          .toList();
      if (fallback.isEmpty) rethrow;
      return (stations: fallback, source: StationSource.fallback);
    }
  }

  @override
  Future<List<RadioStation>> searchStations(String query) async =>
      (await searchStationsResult(query)).stations;

  @override
  Future<StationResult> searchStationsResult(String query) async {
    cancelSearch();
    final token = CancelToken();
    _searchToken = token;
    final code = _countryCode;
    final key = 'search_${base64Url.encode(utf8.encode('$code:$query'))}';
    try {
      final stations = await _browserService.searchStations(
        name: query,
        countryCode: code,
        limit: 50,
        cancelToken: token,
      );
      if (!token.isCancelled && code == _countryCode) {
        for (final station in stations) {
          _knownStations[station.stationuuid] = station;
        }
      }
      if (!token.isCancelled) searchFromCache = false;
      _saveCache('search', key, stations, token);
      return (stations: stations, source: StationSource.network);
    } on DioException catch (error) {
      if (error.type == DioExceptionType.cancel) rethrow;
      final status = error.response?.statusCode;
      if (status != null && status < 500 && status != 408 && status != 429) {
        rethrow;
      }
      List<RadioStation>? cached;
      try {
        cached = await _storage.loadStationCache(key);
      } catch (_) {}
      if (token.isCancelled) {
        throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.cancel,
        );
      }
      if (cached != null) {
        searchFromCache = true;
        return (stations: cached, source: StationSource.cache);
      }
      rethrow;
    }
  }

  void _saveCache(
    String type,
    String key,
    List<RadioStation> stations,
    CancelToken token,
  ) {
    _cacheWrites = _cacheWrites
        .then((_) async {
          if (!token.isCancelled) {
            await _storage.saveStationCache(type, key, stations);
          }
        })
        .catchError((Object error) {
          developer.log(
            'Catalog cache write failed',
            name: 'radio.catalog',
            error: error.runtimeType,
          );
        });
  }

  @override
  void cancelSearch() {
    _searchToken?.cancel();
    _searchToken = null;
  }

  @override
  Future<void> playStation(RadioStation station) async {
    final id = station.stationuuid;
    final candidates = candidatesForStation(station)
        .map((candidate) => candidate.url)
        .toList();
    final started = await _audioService.playStation(
      id,
      station.url,
      candidates: candidates,
      station: station,
    );
    if (started && !id.startsWith('fallback-')) {
      unawaited(_browserService.registerStationClick(id));
    }
  }

  @override
  Future<void> stopStation() => _audioService.stop();

  @override
  Future<void> pauseStation(String stationId) =>
      _audioService.pauseStation(stationId);

  @override
  Future<void> resumeStation(String stationId) =>
      _audioService.resumeStation(stationId);

  @override
  Future<void> refreshServers() async {
    await _browserService.refreshServers();
  }

  /// Резервные данные на случай проблем с API
  List<RadioStation> _getFallbackStations() {
    return [
      RadioStation(
        stationuuid: 'fallback-1',
        name: 'Радио Маяк',
        url: 'https://icecast-radiomayak.cdnvideo.ru/radiomayak',
        favicon: 'https://via.placeholder.com/150/FF6B6B/FFFFFF?text=МАЯК',
        country: 'Russia',
        countrycode: 'RU',
        language: 'russian',
        tags: 'news,music',
        votes: 100,
        bitrate: 128,
        codec: 'MP3',
      ),
      RadioStation(
        stationuuid: 'fallback-2',
        name: 'Европа Плюс',
        url: 'https://ep256.hostingradio.ru:8052/europaplus256.mp3',
        favicon: 'https://via.placeholder.com/150/4ECDC4/FFFFFF?text=ЕВРОПА+',
        country: 'Russia',
        countrycode: 'RU',
        language: 'russian',
        tags: 'pop,hits',
        votes: 95,
        bitrate: 256,
        codec: 'MP3',
      ),
      RadioStation(
        stationuuid: 'fallback-3',
        name: 'BBC World Service',
        url: 'https://stream.live.vc.bbcmedia.co.uk/bbc_world_service',
        favicon: 'https://via.placeholder.com/150/45B7D1/FFFFFF?text=BBC',
        country: 'United Kingdom',
        countrycode: 'GB',
        language: 'english',
        tags: 'news,world',
        votes: 150,
        bitrate: 128,
        codec: 'AAC',
      ),
    ];
  }

  @override
  void dispose() {
    _disposed = true;
    _playlistToken?.cancel();
    _catalogToken?.cancel();
    cancelSearch();
    unawaited(
      _audioService.dispose().catchError((Object error) {
        developer.log(
          'Player disposal failed',
          name: 'radio.playback',
          error: error.runtimeType,
        );
      }),
    );
    _browserService.dispose();
  }
}
