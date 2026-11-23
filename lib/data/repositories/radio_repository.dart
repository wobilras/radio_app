import 'dart:async';
import 'dart:developer' as developer;
import 'dart:convert';

import 'package:dio/dio.dart';

import '../models/radio_station.dart';
import '../models/radio_country.dart';
import '../radio_browser.dart';
import '../radio_player.dart';
import '../storage.dart';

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

class RadioRepositoryImpl
    implements RadioRepository, CancelableSearch, CountryCatalog, CacheStatus {
  RadioRepositoryImpl({
    RadioBrowserService? browserService,
    AudioPlayerService? audioService,
    StorageService? storage,
  }) : _browserService = browserService ?? RadioBrowserService(),
       _audioService = audioService ?? AudioPlayerService(),
       _storage = storage ?? StorageService();

  final RadioBrowserService _browserService;
  final AudioPlayerService _audioService;
  final StorageService _storage;
  Future<void> _cacheWrites = Future.value();
  CancelToken? _searchToken;
  CancelToken? _catalogToken;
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
  String? get currentStationId => _audioService.currentStationId;

  @override
  Future<void> initialize() async {
    await _audioService.initialize();
  }

  @override
  Future<List<RadioStation>> getRadioStations() async {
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
      if (!token.isCancelled) catalogFromCache = false;
      _saveCache('catalog', 'catalog_$code', result, token);
      return result;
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
        return cached;
      }
      catalogFromCache = false;
      final fallback = _getFallbackStations()
          .where((station) => station.countrycode == code)
          .toList();
      if (fallback.isEmpty) rethrow;
      return fallback;
    }
  }

  @override
  Future<List<RadioStation>> searchStations(String query) async {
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
      if (!token.isCancelled) searchFromCache = false;
      _saveCache('search', key, stations, token);
      return stations;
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
        return cached;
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
    final started = await _audioService.playStation(id, station.url);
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
