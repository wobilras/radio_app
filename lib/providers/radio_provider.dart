import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/material.dart';

import '../data/models/radio_station.dart';
import '../data/radio_player.dart';
import '../data/repositories/radio_repository.dart';
import '../data/storage.dart';
import '../data/models/radio_country.dart';

enum TabType { stations, favorites }

class RadioProvider extends ChangeNotifier {
  final RadioRepository _repository;
  final StorageService _storage;

  List<RadioStation> _stations = [];
  List<RadioStation> _favoriteStations = [];
  Future<void> _favoriteChanges = Future.value();
  List<RadioStation> _searchResults = [];
  bool _disposed = false;
  bool _isLoading = false;
  Future<void>? _catalogLoad;
  int _catalogRequest = 0;
  String _countryCode = 'RU';
  bool _countryReady = false;
  Future<void> _countrySaves = Future.value();
  int _countrySelection = 0;
  String? _countryError;
  bool _catalogFromCache = false;
  bool _searchFromCache = false;
  bool _isSearching = false;
  bool _playbackBusy = false;
  String? _pendingPlaybackId;
  int _playbackRequest = 0;
  String? _catalogError;
  String? _searchError;
  String? _favoritesError;
  ({String message, Future<void> Function() retry, String retryTooltip})?
  _commandFailure;
  TabType _currentTab = TabType.stations;
  String _searchQuery = '';
  int _searchRequest = 0;
  final TextEditingController _searchController = TextEditingController();
  late RadioPlayback _playback;
  late final StreamSubscription<RadioPlayback> _playbackSubscription;
  Timer? _searchDebounceTimer;

  List<RadioStation> get stations => List.unmodifiable(_stations);
  List<RadioStation> get favoriteStations =>
      List.unmodifiable(_favoriteStations);
  List<RadioStation> get searchResults => List.unmodifiable(_searchResults);
  bool get isLoading =>
      _currentTab == TabType.stations && _searchQuery.isEmpty && _isLoading;
  bool get isSearching => _isSearching;
  String? get currentPlayingId => switch (_playback.phase) {
    RadioPlaybackPhase.playing ||
    RadioPlaybackPhase.buffering => currentStation?.stationuuid,
    _ => null,
  };
  RadioStation? get currentStation => _playback.station;
  bool get isPaused => _playback.phase == RadioPlaybackPhase.paused;
  bool get isBuffering =>
      _playback.phase == RadioPlaybackPhase.buffering ||
      _playback.phase == RadioPlaybackPhase.loading;
  String? get icyTitle => _playback.icyTitle;
  bool get playbackBusy => _playbackBusy || _pendingPlaybackId != null;
  String? get catalogError => _currentTab == TabType.favorites
      ? null
      : (_searchQuery.isEmpty ? _catalogError : _searchError);
  String? get favoritesError => _favoritesError;
  ({String message, Future<void> Function() retry, String retryTooltip})?
  get playbackFailure {
    final station = currentStation;
    return _commandFailure ??
        (_playback.phase == RadioPlaybackPhase.failed && station != null
            ? (
                message: 'Не удалось воспроизвести станцию.',
                retry: () => _startPlayback(station),
                retryTooltip: 'Повторить воспроизведение',
              )
            : null);
  }

  bool get hasFallbackStations =>
      _currentTab == TabType.stations &&
      _searchQuery.isEmpty &&
      _stations.isNotEmpty &&
      _stations.every((station) => station.stationuuid.startsWith('fallback-'));
  TabType get currentTab => _currentTab;
  String get searchQuery => _searchQuery;
  TextEditingController get searchController => _searchController;
  String get countryCode => _countryCode;
  String? get countryError => _countryError;
  bool get showingCachedStations =>
      _currentTab == TabType.stations &&
      (_searchQuery.isEmpty ? _catalogFromCache : _searchFromCache);

  List<RadioStation> get filteredStations {
    if (_currentTab == TabType.favorites) {
      final query = _searchQuery.toLowerCase();
      if (query.isEmpty) return favoriteStations;
      return List.unmodifiable(
        _favoriteStations.where(
          (station) => station.name.toLowerCase().contains(query),
        ),
      );
    }
    return _searchQuery.isEmpty ? stations : searchResults;
  }

  RadioProvider({required this._repository, required this._storage}) {
    _searchController.addListener(_onSearchChanged);
    _playback = _repository.playback;
    _playbackSubscription = _repository.playbackStream.listen((state) {
      if (_disposed || state != _repository.playback) return;
      if (state.station != _playback.station ||
          state.phase != _playback.phase) {
        _commandFailure = null;
      }
      _playback = state;
      _publish();
    });
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      await _repository.initialize();
      if (_disposed) return;
      await _loadFavoriteStations();
      if (_disposed) return;
      unawaited(_restoreLegacyFavorites());
      String? saved;
      try {
        saved = await _storage.loadCountryCode();
      } catch (_) {}
      if (_disposed) return;
      if (_countrySelection == 0) {
        _countryCode =
            RadioCountry.normalizeCode(saved) ??
            RadioCountry.normalizeCode(
              WidgetsBinding.instance.platformDispatcher.locale.countryCode,
            ) ??
            'RU';
      }
      final repository = _repository;
      if (repository is CountryCatalog) {
        (repository as CountryCatalog).setCountryCode(_countryCode);
      }
      _countryReady = true;
      _publish();
      if (_currentTab == TabType.stations && _searchQuery.isNotEmpty) {
        unawaited(reloadActive());
      }
      await loadStations();
    } catch (_) {
      _catalogError = 'Не удалось запустить радио.';
      _publish();
    }
  }

  Future<void> _restoreLegacyFavorites() async {
    final repository = _repository;
    if (repository is! CountryCatalog) return;
    try {
      final ids = await _storage.loadUnresolvedFavoriteIds();
      for (final id in ids) {
        if (_disposed) return;
        try {
          final station = await (repository as CountryCatalog).getStationById(
            id,
          );
          if (station != null && !_disposed) {
            await _queueFavoriteChange(() async {
              _favoriteStations = await _storage.resolveFavorites([station]);
            });
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  void _onSearchChanged() {
    final query = _searchController.text.trim();
    if (_searchQuery == query) return;
    _searchQuery = query;

    if (_currentTab == TabType.stations) {
      _resetCatalogSearch();
      _isSearching = query.isNotEmpty;
      if (_isSearching && _countryReady) {
        final request = _searchRequest;
        _searchDebounceTimer = Timer(const Duration(milliseconds: 500), () {
          unawaited(_performSearch(query, request));
        });
      }
    }
    _publish();
  }

  void _resetCatalogSearch() {
    final repository = _repository;
    if (repository is CancelableSearch) {
      (repository as CancelableSearch).cancelSearch();
    }
    _searchDebounceTimer?.cancel();
    _searchRequest++;
    _searchError = null;
    _searchResults = [];
    _searchFromCache = false;
    _isSearching = false;
  }

  Future<List<RadioCountry>> loadCountries() async {
    final repository = _repository;
    if (repository is CountryCatalog) {
      try {
        final countries = List<RadioCountry>.of(
          await (repository as CountryCatalog).getCountries(),
        );
        if (countries.isNotEmpty) {
          try {
            await _storage.saveCountries(countries);
          } catch (_) {}
          if (!countries.any((country) => country.code == _countryCode)) {
            countries.add(RadioCountry(code: _countryCode, name: _countryCode));
          }
          return countries;
        }
      } catch (_) {}
    }
    try {
      final cached = await _storage.loadCountries();
      if (cached.isNotEmpty) {
        if (!cached.any((country) => country.code == _countryCode)) {
          cached.add(RadioCountry(code: _countryCode, name: _countryCode));
        }
        return cached;
      }
    } catch (_) {}
    return [
      const RadioCountry(code: 'RU', name: 'Россия'),
      const RadioCountry(code: 'DE', name: 'Германия'),
      const RadioCountry(code: 'US', name: 'США'),
      const RadioCountry(code: 'UA', name: 'Украина'),
      if (!{'RU', 'DE', 'US', 'UA'}.contains(_countryCode))
        RadioCountry(code: _countryCode, name: _countryCode),
    ];
  }

  Future<void> selectCountry(String value) async {
    final code = RadioCountry.normalizeCode(value);
    if (code == null) return;
    final selection = ++_countrySelection;
    final changed = code != _countryCode;
    _countryCode = code;
    _countryError = null;
    if (changed) {
      final repository = _repository;
      if (repository is CountryCatalog) {
        (repository as CountryCatalog).setCountryCode(code);
      }
      _catalogRequest++;
      _searchRequest++;
      _searchDebounceTimer?.cancel();
      _stations = [];
      _searchResults = [];
      _catalogFromCache = false;
      _searchFromCache = false;
      _catalogLoad = null;
      if (_countryReady) {
        unawaited(loadStations());
        if (_searchQuery.isNotEmpty && _currentTab == TabType.stations) {
          unawaited(reloadActive());
        }
      }
    }
    _publish();
    final save = _countrySaves.then((_) => _storage.saveCountryCode(code));
    _countrySaves = save.catchError((Object _) {});
    try {
      await save;
    } catch (_) {
      if (!_disposed && selection == _countrySelection) {
        _countryError = 'Не удалось сохранить страну.';
        _publish();
      }
    }
  }

  void setCurrentTab(TabType tab) {
    if (_currentTab == tab) return;
    if (_currentTab == TabType.stations) _resetCatalogSearch();
    _currentTab = tab;
    _searchQuery = '';
    clearSearch();
    _publish();
  }

  void clearSearch() => _searchController.clear();

  Future<void> reloadActive() async {
    if (_currentTab == TabType.favorites) {
      await _loadFavoriteStations();
      return;
    }
    final query = _searchQuery;
    if (query.isEmpty) return loadStations();

    _searchDebounceTimer?.cancel();
    final request = ++_searchRequest;
    _searchError = null;
    _setSearching(true);
    await _performSearch(query, request);
  }

  Future<void> _performSearch(String query, int request) async {
    try {
      final repository = _repository;
      final (:stations, :source) = repository is StationCatalogResults
          ? await (repository as StationCatalogResults).searchStationsResult(
              query,
            )
          : (
              stations: await repository.searchStations(query),
              source:
                  repository is CacheStatus &&
                      (repository as CacheStatus).searchFromCache
                  ? StationSource.cache
                  : StationSource.unknown,
            );
      if (!_disposed && request == _searchRequest) {
        _searchResults = stations;
        _searchFromCache = source == StationSource.cache;
        _searchError = null;
        if (stations.isNotEmpty) {
          await _queueFavoriteChange(() async {
            if (_disposed || request != _searchRequest) return;
            _favoriteStations = await _storage.resolveFavorites(
              stations,
              refreshExisting: source == StationSource.network,
            );
          });
        }
      }
    } catch (error) {
      if (!_disposed && request == _searchRequest) {
        developer.log(
          'Station search failed',
          name: 'radio.catalog',
          error: error.runtimeType,
        );
        _searchError = error is FormatException
            ? 'Каталог вернул повреждённые данные.'
            : 'Не удалось выполнить поиск станций.';
      }
    } finally {
      if (request == _searchRequest) _setSearching(false);
    }
  }

  bool isFavorite(String stationId) {
    return _favoriteStations.any((station) => station.stationuuid == stationId);
  }

  Future<void> toggleFavorite(RadioStation station) {
    return _queueFavoriteChange(() async {
      final favorites = await _storage.toggleFavorite(station);
      if (!_disposed) _favoriteStations = favorites;
    });
  }

  Future<void> _queueFavoriteChange(Future<void> Function() change) {
    return _favoriteChanges = _favoriteChanges.then((_) async {
      if (_disposed) return;
      try {
        await change();
        _favoritesError = null;
        _publish();
      } catch (_) {
        _favoritesError = 'Не удалось сохранить избранное.';
        _publish();
      }
    });
  }

  Future<void> loadStations() {
    if (_catalogLoad != null) return _catalogLoad!;
    late final Future<void> load;
    load = _loadCatalog().whenComplete(() {
      if (identical(_catalogLoad, load)) _catalogLoad = null;
    });
    return _catalogLoad = load;
  }

  Future<void> _loadCatalog() async {
    final request = ++_catalogRequest;
    _catalogError = null;
    _setLoading(true);
    try {
      final repository = _repository;
      final (:stations, :source) = repository is StationCatalogResults
          ? await (repository as StationCatalogResults).getRadioStationsResult()
          : (
              stations: await repository.getRadioStations(),
              source:
                  repository is CacheStatus &&
                      (repository as CacheStatus).catalogFromCache
                  ? StationSource.cache
                  : StationSource.unknown,
            );
      if (_disposed || request != _catalogRequest) return;
      _stations = stations;
      _catalogFromCache = source == StationSource.cache;
      if (stations.isNotEmpty) {
        await _queueFavoriteChange(() async {
          if (_disposed || request != _catalogRequest) return;
          _favoriteStations = await _storage.resolveFavorites(
            stations,
            refreshExisting: source == StationSource.network,
          );
        });
      }
    } catch (error) {
      if (_disposed || request != _catalogRequest) return;
      developer.log(
        'Catalog load failed',
        name: 'radio.catalog',
        error: error.runtimeType,
      );
      _catalogError = error is FormatException
          ? 'Каталог вернул повреждённые данные.'
          : 'Не удалось загрузить каталог.';
    } finally {
      if (request == _catalogRequest) _setLoading(false);
    }
  }

  Future<void> refreshServers() async {
    await _repository.refreshServers();
    if (!_disposed) await reloadActive();
  }

  Future<void> playStation(RadioStation station) {
    if (isPaused && currentStation?.stationuuid == station.stationuuid) {
      return togglePlayback();
    }
    if ((_pendingPlaybackId ?? currentPlayingId) == station.stationuuid) {
      return stopCurrentStation();
    }
    if (currentStation?.stationuuid != station.stationuuid) {
      _commandFailure = null;
    }
    return _startPlayback(station);
  }

  Future<void> _startPlayback(RadioStation station) {
    return _runPlayback(
      station.stationuuid,
      () => _repository.playStation(station),
      'Не удалось воспроизвести станцию.',
      () => _startPlayback(station),
    );
  }

  Future<void> togglePlayback() async {
    final station = currentStation;
    if (station == null || _playbackBusy || _pendingPlaybackId != null) return;
    final request = ++_playbackRequest;
    final wasPaused = isPaused;
    _playbackBusy = true;
    _publish();
    try {
      if (wasPaused) {
        await _repository.resumeStation(station.stationuuid);
      } else {
        await _repository.pauseStation(station.stationuuid);
      }
      if (request == _playbackRequest) _commandFailure = null;
    } catch (_) {
      if (request == _playbackRequest) {
        _commandFailure = (
          message: 'Не удалось изменить воспроизведение.',
          retry: togglePlayback,
          retryTooltip: 'Повторить воспроизведение',
        );
      }
    } finally {
      if (request == _playbackRequest) _playbackBusy = false;
      _publish();
    }
  }

  Future<void> stopCurrentStation() {
    return _runPlayback(
      null,
      _repository.stopStation,
      'Не удалось остановить воспроизведение.',
      stopCurrentStation,
      retryTooltip: 'Повторить остановку',
    );
  }

  Future<void> _runPlayback(
    String? pendingId,
    Future<void> Function() action,
    String message,
    Future<void> Function() retry, {
    String retryTooltip = 'Повторить воспроизведение',
  }) async {
    final request = ++_playbackRequest;
    _playbackBusy = false;
    _pendingPlaybackId = pendingId;
    try {
      await action();
      if (request == _playbackRequest) _commandFailure = null;
    } catch (error) {
      if (request == _playbackRequest) {
        developer.log(
          'Playback command failed for ${pendingId ?? 'stop'}',
          name: 'radio.playback',
          error: error.runtimeType,
        );
        _commandFailure = (
          message: message,
          retry: retry,
          retryTooltip: retryTooltip,
        );
      }
    } finally {
      if (request == _playbackRequest) {
        _pendingPlaybackId = null;
        _publish();
      }
    }
  }

  Future<void> _loadFavoriteStations() {
    return _queueFavoriteChange(() async {
      final favorites = await _storage.loadFavoriteStations();
      if (!_disposed) _favoriteStations = favorites;
    });
  }

  void _setLoading(bool loading) {
    if (!_disposed && _isLoading != loading) {
      _isLoading = loading;
      _publish();
    }
  }

  void _setSearching(bool searching) {
    if (!_disposed && _isSearching != searching) {
      _isSearching = searching;
      _publish();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _searchDebounceTimer?.cancel();
    _playbackSubscription.cancel();
    _searchController.dispose();
    _repository.dispose();
    super.dispose();
  }
}
