import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/radio_audio_handler.dart';
import 'package:radio_app/data/radio_browser.dart';
import 'package:radio_app/data/radio_player.dart';
import 'package:radio_app/data/repositories/radio_repository.dart';
import 'package:radio_app/data/storage.dart';
import 'package:radio_app/presentation/screens/main_screen.dart';
import 'package:radio_app/presentation/widgets/mini_player.dart';
import 'package:radio_app/presentation/widgets/radio_station_tile.dart';
import 'package:radio_app/providers/radio_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'radio_player_test.dart' show FakeAudioPlayer;

class FakeRadioRepository implements RadioRepository {
  @override
  Future<void> pauseStation(String stationId) async =>
      _emit(playback.station, RadioPlaybackPhase.paused);

  @override
  Future<void> resumeStation(String stationId) async =>
      _emit(playback.station, RadioPlaybackPhase.playing);
  final _states = StreamController<RadioPlayback>.broadcast();
  Completer<void>? startup;
  Completer<List<RadioStation>>? catalog;
  int catalogLoads = 0;
  Future<List<RadioStation>> Function(String)? onSearch;
  Future<void> Function(RadioStation)? onPlay;
  final stations = [
    RadioStation(
      stationuuid: 'one',
      name: 'Station One',
      url: 'https://example.test/one',
    ),
    RadioStation(
      stationuuid: 'two',
      name: 'Station Two',
      url: 'https://example.test/two',
    ),
  ];
  RadioPlayback _playback = (
    station: null,
    phase: RadioPlaybackPhase.idle,
    icyTitle: null,
  );

  @override
  RadioPlayback get playback => _playback;

  @override
  Stream<RadioPlayback> get playbackStream => _states.stream;

  void _emit(RadioStation? station, RadioPlaybackPhase phase) {
    _playback = (station: station, phase: phase, icyTitle: null);
    _states.add(_playback);
  }

  @override
  Future<void> initialize() async => startup?.future;

  @override
  Future<List<RadioStation>> getRadioStations() async {
    catalogLoads++;
    final pending = catalog;
    return pending == null ? stations : await pending.future;
  }

  @override
  Future<List<RadioStation>> searchStations(String query) async {
    final search = onSearch;
    if (search != null) return search(query);
    return stations.where((station) => station.name.contains(query)).toList();
  }

  @override
  Future<void> refreshServers() async {}

  @override
  Future<void> playStation(RadioStation station) async {
    _emit(station, RadioPlaybackPhase.loading);
    try {
      await onPlay?.call(station);
      _emit(station, RadioPlaybackPhase.playing);
    } catch (_) {
      _emit(station, RadioPlaybackPhase.failed);
      rethrow;
    }
  }

  @override
  Future<void> stopStation() async {
    _emit(null, RadioPlaybackPhase.idle);
  }

  @override
  void dispose() => unawaited(_states.close());
}

class FavoritesBrowser extends Fake implements RadioBrowserService {
  Completer<List<RadioStation>>? catalog;
  final search = Completer<List<RadioStation>>();

  @override
  Future<List<RadioStation>> getStationsByCountry(
    String code, {
    CancelToken? cancelToken,
  }) async {
    if (catalog case final request?) return request.future;
    throw DioException(
      requestOptions: RequestOptions(),
      type: DioExceptionType.connectionError,
    );
  }

  @override
  Future<List<RadioStation>> searchStations({
    String? name,
    String? country,
    String? countryCode,
    String? tag,
    int limit = 50,
    CancelToken? cancelToken,
  }) => search.future;

  @override
  Future<RadioStation?> getStationById(
    String id, {
    CancelToken? cancelToken,
  }) async => null;

  @override
  Future<void> registerStationClick(String id) async {}

  @override
  void dispose() {}
}

class FirstReadFailsStorage extends StorageService {
  bool _fail = true;

  @override
  Future<List<RadioStation>> loadFavoriteStations() async {
    if (_fail) {
      _fail = false;
      throw StateError('Temporary read failure');
    }
    return super.loadFavoriteStations();
  }
}

class SharedPlaybackRepository extends FakeRadioRepository {
  SharedPlaybackRepository(this.service);

  final AudioPlayerService service;

  @override
  RadioPlayback get playback => service.playback;

  @override
  Stream<RadioPlayback> get playbackStream => service.playbackStream;

  @override
  Future<void> playStation(RadioStation station) async {
    await service.playStation(
      station.stationuuid,
      station.url,
      station: station,
    );
  }

  @override
  Future<void> pauseStation(String stationId) =>
      service.pauseStation(stationId);

  @override
  Future<void> resumeStation(String stationId) =>
      service.resumeStation(stationId);

  @override
  Future<void> stopStation() => service.stop();

  @override
  void dispose() {
    unawaited(service.dispose());
    super.dispose();
  }
}

void main() {
  testWidgets('network updates favorites, offline cache and removal survive', (
    tester,
  ) async {
    final old = RadioStation(
      stationuuid: 'saved',
      name: 'Saved station',
      url: 'https://example.test/old',
    );
    final fresh = RadioStation(
      stationuuid: old.stationuuid,
      name: old.name,
      url: 'https://example.test/new',
    );
    final legacy = RadioStation(
      stationuuid: 'legacy',
      name: 'Legacy station',
      url: 'https://example.test/legacy',
    );
    SharedPreferences.setMockInitialValues({
      'catalog_country_code': 'RU',
      'favorite_stations': [
        jsonEncode(old.toJson()),
        jsonEncode(legacy.stationuuid),
      ],
    });
    final storage = StorageService();
    final online = FavoritesBrowser()
      ..catalog = Completer<List<RadioStation>>();
    final firstPlayer = FakeAudioPlayer();
    final first = RadioProvider(
      repository: RadioRepositoryImpl(
        browserService: online,
        audioService: AudioPlayerService(playerFactory: () => firstPlayer),
        storage: storage,
      ),
      storage: storage,
    );
    await tester.pump();
    final load = first.loadStations();
    online.catalog!.complete([fresh, legacy]);
    await load;
    first.setCurrentTab(TabType.favorites);
    expect(first.filteredStations.map((station) => station.url), [
      fresh.url,
      legacy.url,
    ]);
    await first.playStation(first.filteredStations.first);
    expect(firstPlayer.loaded, [fresh.url]);
    first.dispose();
    await tester.pump();

    await storage.saveStationCache('catalog', 'catalog_RU', [old]);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final offline = FavoritesBrowser();
    final secondPlayer = FakeAudioPlayer();
    final second = RadioProvider(
      repository: RadioRepositoryImpl(
        browserService: offline,
        audioService: AudioPlayerService(playerFactory: () => secondPlayer),
        storage: StorageService(),
      ),
      storage: StorageService(),
    );
    addTearDown(second.dispose);
    await tester.pump();
    await second.loadStations();
    expect(second.stations.single.url, old.url);
    second.setCurrentTab(TabType.favorites);
    expect(second.filteredStations.first.url, fresh.url);
    await second.playStation(second.filteredStations.first);
    expect(secondPlayer.loaded, [fresh.url]);

    second.setCurrentTab(TabType.stations);
    second.searchController.text = 'saved';
    final search = second.reloadActive();
    final removing = second.toggleFavorite(fresh);
    final freshLegacy = RadioStation(
      stationuuid: legacy.stationuuid,
      name: legacy.name,
      url: 'https://example.test/new-legacy',
    );
    offline.search.complete([old, freshLegacy]);
    await Future.wait([search, removing]);
    second.setCurrentTab(TabType.favorites);
    expect(second.filteredStations.map((station) => station.stationuuid), [
      'legacy',
    ]);
    await prefs.reload();
    expect((await storage.loadFavoriteStations()).single.url, freshLegacy.url);
  });

  testWidgets('mini player retries a failed stop from the playback stream', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final native = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => native);
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => RadioProvider(
          repository: SharedPlaybackRepository(service),
          storage: StorageService(),
        ),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final tile = find.descendant(
      of: find.byType(RadioStationTile),
      matching: find.text('Station One'),
    );
    final miniStation = find.descendant(
      of: find.byType(MiniPlayer),
      matching: find.text('Station One'),
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(miniStation, findsOneWidget);

    final gate = Completer<void>();
    native.stopGate = gate;
    await tester.tap(tile);
    await tester.pump();
    gate.completeError(StateError('stop failed'));
    await tester.pumpAndSettle();

    expect(miniStation, findsOneWidget);
    expect(find.text('Не удалось остановить воспроизведение.'), findsOneWidget);
    final retry = find.byTooltip('Повторить остановку');
    expect(retry, findsOneWidget);
    expect(native.state.playing, isTrue);

    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(native.state.playing, isFalse);
    expect(service.playback.phase, RadioPlaybackPhase.idle);
    expect(miniStation, findsNothing);
    expect(retry, findsNothing);
  });

  testWidgets('wide player grows when long ICY metadata arrives', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(752, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final native = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => native);
    final provider = RadioProvider(
      repository: SharedPlaybackRepository(service),
      storage: StorageService(),
    );
    addTearDown(provider.dispose);

    const stationName = 'Радио 7 на семи холмах - Настроение счастья';
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(
          home: Scaffold(bottomNavigationBar: MiniPlayer()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await provider.playStation(
      RadioStation(
        stationuuid: 'radio7',
        name: stationName,
        url: 'https://example.test/radio7',
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(stationName));
    await tester.pumpAndSettle();

    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.maxScrollExtent, 0);

    native.emitIcy(
      'Исполнитель с длинным названием - Длинное название композиции '
      'из нескольких строк, которое приходит из эфира радиостанции',
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Исполнитель с длинным названием').hitTestable(),
      findsOneWidget,
    );
    expect(scrollable.position.maxScrollExtent, 0);
    expect(find.byTooltip('Пауза').hitTestable(), findsOneWidget);

    tester.view.physicalSize = const Size(752, 500);
    await tester.pumpAndSettle();
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
  });

  testWidgets(
    'system playback changes reach the UI and ICY stays in the sheet',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final native = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => native);
      final handler = RadioAudioHandler(service);
      final repository = SharedPlaybackRepository(service);
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      addTearDown(provider.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await provider.playStation(repository.stations.first);
      native.emitIcy('Artist - First Track');
      await tester.pumpAndSettle();
      expect(find.text('First Track'), findsNothing);

      final miniPlayer = find.byType(MiniPlayer);
      await tester.tap(
        find.descendant(of: miniPlayer, matching: find.text('Station One')),
      );
      await tester.pumpAndSettle();
      expect(find.text('First Track'), findsOneWidget);
      expect(find.text('Artist'), findsOneWidget);

      native.emitIcy('Band - Track - Live');
      await tester.pumpAndSettle();
      expect(find.text('Band - Track - Live'), findsOneWidget);

      await handler.pause();
      await tester.pumpAndSettle();
      expect(provider.isPaused, isTrue);
      expect(find.text('Band - Track - Live'), findsOneWidget);
      expect(handler.mediaItem.value?.title, 'Station One');

      await tester.tap(find.byTooltip('Закрыть'));
      await tester.pumpAndSettle();
      expect(find.text('Band - Track - Live'), findsNothing);

      await handler.play();
      await tester.pumpAndSettle();
      expect(provider.currentPlayingId, 'one');

      await provider.playStation(repository.stations.last);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: miniPlayer, matching: find.text('Station Two')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Сейчас играет'), findsNothing);

      await handler.stop();
      await tester.pumpAndSettle();
      expect(provider.currentStation, isNull);
      expect(
        find.descendant(of: miniPlayer, matching: find.text('Station Two')),
        findsNothing,
      );
      expect(find.byTooltip('Закрыть'), findsNothing);
    },
  );

  testWidgets(
    'late playback failure keeps the selected station available for retry',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final native = FakeAudioPlayer();
      final service = AudioPlayerService(
        playerFactory: () => native,
        retryDelays: const [],
      );
      final repository = SharedPlaybackRepository(service);
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      addTearDown(provider.dispose);
      await tester.pump();
      await tester.pump();
      await provider.playStation(repository.stations.first);
      await tester.pump();
      native.errors.add(PlayerException(1, 'failed', null));
      await tester.pump();
      expect(provider.currentStation?.stationuuid, 'one');
      expect(provider.currentPlayingId, isNull);
      expect(provider.playbackFailure, isNotNull);
      await provider.playbackFailure!.retry();
      await tester.pump();
      expect(provider.playbackFailure, isNull);
    },
  );
  testWidgets('Expanded player toggles the current favorite', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => RadioProvider(
          repository: FakeRadioRepository(),
          storage: StorageService(),
        ),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Station One'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Station One').last);
    await tester.pumpAndSettle();
    final sheet = find.byType(BottomSheet);
    Finder button(String label) => find.descendant(
      of: sheet,
      matching: find.byTooltip('$label Station One'),
    );
    await tester.tap(button('Добавить в избранное'));
    await tester.pumpAndSettle();
    expect(button('Убрать из избранного'), findsOneWidget);
    expect(
      (await StorageService().loadFavoriteStations()).single.name,
      'Station One',
    );
    await tester.tap(button('Убрать из избранного'));
    await tester.pumpAndSettle();
    expect(button('Добавить в избранное'), findsOneWidget);
  });
  testWidgets('Mini player favorite stays separated from playback', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const name = 'A very long radio station name that does not fit on a phone';
    final repository = FakeRadioRepository()
      ..stations[0] = RadioStation(
        stationuuid: 'one',
        name: name,
        url: 'https://example.test/one',
      );
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) =>
            RadioProvider(repository: repository, storage: StorageService()),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(name));
    await tester.pumpAndSettle();
    final player = find.byType(MiniPlayer);
    Finder favorite(String action) =>
        find.descendant(of: player, matching: find.byTooltip('$action $name'));
    final add = favorite('Добавить в избранное');
    final pause = find.descendant(
      of: player,
      matching: find.byTooltip('Пауза'),
    );
    expect(
      tester.getRect(pause).left - tester.getRect(add).right,
      greaterThanOrEqualTo(24),
    );
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(favorite('Убрать из избранного'), findsOneWidget);
    expect((await StorageService().loadFavoriteStations()).single.name, name);
    await tester.tap(favorite('Убрать из избранного'));
    await tester.pumpAndSettle();
    expect(add, findsOneWidget);
    await tester.tap(pause);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Продолжить'), findsOneWidget);
  });
  testWidgets('Expanded player retries through its playback button', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    var attempts = 0;
    final repository = FakeRadioRepository()
      ..onPlay = (_) async {
        if (++attempts < 3) throw StateError('offline');
      };
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) =>
            RadioProvider(repository: repository, storage: StorageService()),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Station One'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Station One').last);
    await tester.pumpAndSettle();
    final sheet = find.byType(BottomSheet);
    final retry = find.descendant(
      of: sheet,
      matching: find.byTooltip('Повторить воспроизведение'),
    );
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(
      find.descendant(
        of: sheet,
        matching: find.text('Не удалось воспроизвести станцию.'),
      ),
      findsOneWidget,
    );
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(attempts, 3);
    expect(
      find.descendant(
        of: sheet,
        matching: find.text('Не удалось воспроизвести станцию.'),
      ),
      findsNothing,
    );
    expect(
      find.descendant(of: sheet, matching: find.byTooltip('Пауза')),
      findsOneWidget,
    );
  });
  testWidgets('Playback errors remain in mini player and retry succeeds', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    var attempts = 0;
    final repository = FakeRadioRepository()
      ..onPlay = (_) async {
        if (++attempts == 1) throw StateError('offline');
      };
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) =>
            RadioProvider(repository: repository, storage: StorageService()),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Station One'));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось воспроизвести станцию.'), findsOneWidget);
    expect(find.byTooltip('Повторить воспроизведение'), findsOneWidget);
    await tester.tap(find.byTooltip('Повторить воспроизведение'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('Не удалось воспроизвести станцию.'), findsNothing);
    expect(find.byTooltip('Пауза'), findsOneWidget);
  });
  testWidgets('Mini player pauses and opens the station sheet', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = FakeRadioRepository();
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) =>
            RadioProvider(repository: repository, storage: StorageService()),
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Пауза'), findsNothing);
    await tester.tap(find.text('Station One'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Пауза'), findsOneWidget);
    await tester.tap(find.byTooltip('Пауза'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Продолжить'), findsOneWidget);
    await tester.tap(find.text('Station One').last);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Закрыть'), findsOneWidget);
    await tester.tap(find.byTooltip('Продолжить').last);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Пауза'), findsWidgets);
    await tester.tap(find.byTooltip('Закрыть'));
    await tester.pumpAndSettle();
    expect(repository.playback.station?.stationuuid, 'one');
    expect(repository.playback.phase, RadioPlaybackPhase.playing);
  });
  testWidgets('Does not publish or attach listeners after disposal', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final repository = FakeRadioRepository()..startup = Completer<void>();
    final provider = RadioProvider(
      repository: repository,
      storage: StorageService(),
    );
    provider.dispose();
    repository.startup!.complete();
    await tester.pump();
    expect(tester.takeException(), isNull);

    final loadingRepository = FakeRadioRepository()
      ..catalog = Completer<List<RadioStation>>();
    final loadingProvider = RadioProvider(
      repository: loadingRepository,
      storage: StorageService(),
    );
    await tester.pump();
    expect(loadingProvider.isLoading, isTrue);
    loadingProvider.dispose();
    loadingRepository.catalog!.complete(loadingRepository.stations);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'Loads stations, plays the selected station and saves a favorite',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final repository = FakeRadioRepository();
      final storage = StorageService();
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) =>
              RadioProvider(repository: repository, storage: storage),
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Station One'), findsOneWidget);
      expect(find.text('Station Two'), findsOneWidget);
      await tester.tap(find.text('Station Two'));
      await tester.pumpAndSettle();
      expect(repository.playback.station?.stationuuid, 'two');
      expect(
        tester
            .widget<RadioStationTile>(find.byType(RadioStationTile).last)
            .isPlaying,
        isTrue,
      );

      await tester.tap(
        find.descendant(
          of: find.byType(RadioStationTile).last,
          matching: find.byIcon(Icons.favorite_border),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Избранное'));
      await tester.pumpAndSettle();

      expect(find.text('Station Two'), findsNWidgets(2));
      expect(find.text('Station One'), findsNothing);
      expect((await storage.loadFavoriteStations()).single.stationuuid, 'two');
    },
  );

  testWidgets(
    'Favorites search filters immediately and keeps station actions available',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final searches = <String>[];
      final repository = FakeRadioRepository()
        ..onSearch = (query) async {
          searches.add(query);
          return [];
        };
      final jazz = RadioStation(
        stationuuid: 'jazz',
        name: 'Nord Jazz',
        url: 'https://example.test/jazz',
        countrycode: 'DE',
      );
      final storage = StorageService();
      await storage.toggleFavorite(repository.stations.first);
      await storage.toggleFavorite(jazz);
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) =>
              RadioProvider(repository: repository, storage: storage),
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Избранное'));
      await tester.pumpAndSettle();

      final input = find.byType(TextField);
      final jazzTile = find.byKey(const ValueKey('jazz'));
      final firstTile = find.byKey(const ValueKey('one'));
      expect(find.text('Поиск в избранном…'), findsOneWidget);
      expect(firstTile, findsOneWidget);
      expect(jazzTile, findsOneWidget);
      await tester.tap(input);
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      await tester.enterText(input, '  jAzZ  ');
      await tester.pump();
      expect(firstTile, findsNothing);
      expect(jazzTile, findsOneWidget);

      await tester.tap(find.byIcon(Icons.clear));
      await tester.pump();
      expect(firstTile, findsOneWidget);
      expect(jazzTile, findsOneWidget);
      expect(
        tester.getTopLeft(firstTile).dx,
        lessThan(tester.getTopLeft(jazzTile).dx),
      );

      await tester.enterText(input, 'jazz');
      await tester.pumpAndSettle();
      await tester.tap(jazzTile);
      await tester.pumpAndSettle();
      expect(repository.playback.station?.stationuuid, 'jazz');
      await tester.tap(
        find.descendant(of: jazzTile, matching: find.byIcon(Icons.favorite)),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('В избранном по запросу «jazz» ничего не найдено'),
        findsOneWidget,
      );
      expect(find.textContaining('Добавьте станции в избранное'), findsNothing);
      await tester.tap(find.text('Очистить поиск'));
      await tester.pumpAndSettle();
      expect(firstTile, findsOneWidget);
      expect(jazzTile, findsNothing);

      await tester.tap(
        find.descendant(of: firstTile, matching: find.byIcon(Icons.favorite)),
      );
      await tester.pumpAndSettle();
      await tester.enterText(input, 'jazz');
      await tester.pumpAndSettle();
      expect(find.text('Нет избранных станций'), findsOneWidget);
      expect(
        find.textContaining('Добавьте станции в избранное'),
        findsOneWidget,
      );
      expect(searches, isEmpty);
    },
  );

  testWidgets(
    'Switching tabs cancels pending catalog search and clears both scopes',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final searches = <String>[];
      final repository = FakeRadioRepository()
        ..onSearch = (query) async {
          searches.add(query);
          return [];
        };
      final storage = StorageService();
      await storage.toggleFavorite(repository.stations.last);
      final provider = RadioProvider(repository: repository, storage: storage);
      addTearDown(provider.dispose);
      await tester.pump();
      final input = provider.searchController;

      input.text = 'one';
      await tester.pump(const Duration(milliseconds: 200));
      provider.setCurrentTab(TabType.favorites);
      expect(input.text, isEmpty);
      input.text = 'two';
      provider.setCurrentTab(TabType.favorites);
      expect(input.text, 'two');
      expect(provider.filteredStations.single.stationuuid, 'two');
      expect(provider.isSearching, isFalse);
      await tester.pump(const Duration(milliseconds: 500));
      expect(searches, isEmpty);

      await storage.toggleFavorite(
        RadioStation(
          stationuuid: 'regional-two',
          name: 'Station Two Region',
          url: 'https://example.test/regional-two',
        ),
      );
      await provider.reloadActive();
      expect(provider.favoriteStations, hasLength(2));
      expect(input.text, 'two');
      expect(provider.filteredStations.map((item) => item.stationuuid), [
        'two',
        'regional-two',
      ]);
      provider.setCurrentTab(TabType.stations);
      expect(input.text, isEmpty);
      expect(provider.filteredStations, hasLength(2));

      input.text = '   ';
      final changes = <TabType>[];
      provider.addListener(() => changes.add(provider.currentTab));
      provider.setCurrentTab(TabType.favorites);
      expect(input.text, isEmpty);
      expect(changes, [TabType.favorites]);

      provider.setCurrentTab(TabType.stations);
      input.text = 'two';
      await tester.pump(const Duration(milliseconds: 500));
      expect(searches, ['two']);
    },
  );

  testWidgets('A favorites query applies when saved stations finish loading', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final startup = Completer<void>();
    final searches = <String>[];
    final repository = FakeRadioRepository()
      ..startup = startup
      ..onSearch = (query) async {
        searches.add(query);
        return [];
      };
    final storage = StorageService();
    await storage.toggleFavorite(repository.stations.first);
    await storage.toggleFavorite(repository.stations.last);
    final provider = RadioProvider(repository: repository, storage: storage);
    addTearDown(provider.dispose);
    provider.setCurrentTab(TabType.favorites);
    provider.searchController.text = 'two';
    expect(provider.filteredStations, isEmpty);

    startup.complete();
    await tester.pump(const Duration(milliseconds: 500));
    expect(provider.searchQuery, 'two');
    expect(provider.filteredStations.single.stationuuid, 'two');
    expect(provider.isSearching, isFalse);
    expect(searches, isEmpty);
  });

  testWidgets(
    'Search ignores caret changes and results from an earlier identical query',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final requests = <Completer<List<RadioStation>>>[];
      final repository = FakeRadioRepository()
        ..onSearch = (_) {
          final pending = Completer<List<RadioStation>>();
          requests.add(pending);
          return pending.future;
        };
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      addTearDown(provider.dispose);
      final input = provider.searchController;
      input.text = 'a';
      input.selection = const TextSelection.collapsed(offset: 1);
      input.text = 'a ';
      await tester.pump(const Duration(milliseconds: 500));
      expect(requests, hasLength(1));
      input.text = 'b';
      await tester.pump(const Duration(milliseconds: 500));
      input.text = 'a';
      await tester.pump(const Duration(milliseconds: 500));
      expect(requests, hasLength(3));

      requests[2].complete([repository.stations.last]);
      await tester.pump();
      requests[0].complete([repository.stations.first]);
      requests[1].complete([]);
      await tester.pump();
      expect(provider.searchResults.single.stationuuid, 'two');
      expect(provider.isSearching, isFalse);
      provider.clearSearch();
      expect(provider.searchResults, isEmpty);
    },
  );

  testWidgets('Retry uses the failed play or search operation', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final plays = <String>[];
    final searches = <String>[];
    final repository = FakeRadioRepository()
      ..onPlay = (station) async {
        plays.add(station.stationuuid);
        if (plays.length == 1) throw StateError('offline');
      }
      ..onSearch = (query) async {
        searches.add(query);
        if (searches.length == 1) throw StateError('offline');
        return [];
      };
    final provider = RadioProvider(
      repository: repository,
      storage: StorageService(),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => provider,
        child: const MaterialApp(home: MainScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await provider.playStation(repository.stations.first);
    await tester.pump();
    expect(find.text('Station Two'), findsOneWidget);
    await provider.playbackFailure!.retry();
    await tester.pump();
    expect(plays, ['one', 'one']);
    expect(provider.playbackFailure, isNull);

    provider.searchController.text = 'jazz';
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(provider.catalogError, isNotNull);
    await provider.reloadActive();
    await tester.pump();
    expect(provider.catalogError, isNull);
    expect(provider.searchResults, isEmpty);
    expect(searches, ['jazz', 'jazz']);
  });

  testWidgets(
    'Favorites stay visible while catalog loads and stale search completes',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final repository = FakeRadioRepository()
        ..catalog = Completer<List<RadioStation>>();
      final firstSearch = Completer<List<RadioStation>>();
      repository.onSearch = (_) => firstSearch.future;
      final storage = StorageService();
      await storage.toggleFavorite(repository.stations.last);
      final provider = RadioProvider(repository: repository, storage: storage);
      addTearDown(provider.dispose);
      await tester.pump();
      expect(repository.catalogLoads, 1);

      provider.searchController.text = 'a';
      await tester.pump(const Duration(milliseconds: 500));
      provider.setCurrentTab(TabType.favorites);
      firstSearch.complete([repository.stations.first]);
      await tester.pump();
      expect(provider.isLoading, isFalse);
      expect(provider.searchQuery, isEmpty);
      expect(provider.searchResults, isEmpty);
      expect(provider.filteredStations.single.stationuuid, 'two');
      await provider.reloadActive();
      expect(repository.catalogLoads, 1);

      provider.setCurrentTab(TabType.stations);
      final retry = provider.loadStations();
      expect(repository.catalogLoads, 1);
      repository.catalog!.complete(repository.stations);
      await retry;
      expect(provider.filteredStations, hasLength(2));
    },
  );

  testWidgets(
    'Recovery actions stay reachable with large text and a keyboard',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      var fails = true;
      final repository = FakeRadioRepository()
        ..onSearch = (_) async {
          if (fails) throw StateError('offline');
          return [];
        };
      await tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) =>
              RadioProvider(repository: repository, storage: StorageService()),
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
            home: const MainScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'jazz');
      tester.view.viewInsets = const FakeViewPadding(bottom: 280);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final retry = find.widgetWithText(TextButton, 'Повторить');
      await tester.ensureVisible(retry);
      await tester.pumpAndSettle();
      expect(retry.hitTestable(), findsOneWidget);
      fails = false;
      await tester.tap(retry);
      await tester.pumpAndSettle();
      final refresh = find.widgetWithText(OutlinedButton, 'Обновить серверы');
      await tester.ensureVisible(refresh);
      await tester.pumpAndSettle();
      expect(refresh.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Adding a favorite after a failed read preserves stored cards', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final repository = FakeRadioRepository()
      ..catalog = Completer<List<RadioStation>>();
    await StorageService().toggleFavorite(repository.stations.first);
    final storage = FirstReadFailsStorage();
    final provider = RadioProvider(repository: repository, storage: storage);
    addTearDown(provider.dispose);
    await tester.pump();
    expect(provider.favoriteStations, isEmpty);
    await provider.toggleFavorite(repository.stations.last);
    final reloaded = await StorageService().loadFavoriteStations();
    expect(reloaded.map((station) => station.stationuuid), ['one', 'two']);
    repository.catalog!.complete(repository.stations);
    await tester.pump();
  });
}
