import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:provider/provider.dart';
import 'package:radio_app/presentation/screens/main_screen.dart';
import 'package:radio_app/data/models/radio_country.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/repositories/radio_repository.dart';
import 'package:radio_app/data/storage.dart';
import 'package:radio_app/data/radio_browser.dart';
import 'package:radio_app/data/radio_player.dart';
import 'package:radio_app/providers/radio_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class CountryRepository extends Fake
    implements RadioRepository, CountryCatalog {
  String code = 'RU';
  final requests = <String, Completer<List<RadioStation>>>{};
  final searchCountries = <String>[];
  final _playbackChanges = StreamController<RadioPlayback>.broadcast();
  RadioPlayback _playback = (
    station: null,
    phase: RadioPlaybackPhase.idle,
    icyTitle: null,
  );
  @override
  RadioPlayback get playback => _playback;
  @override
  Stream<RadioPlayback> get playbackStream => _playbackChanges.stream;
  @override
  Future<void> initialize() async {}
  @override
  void setCountryCode(String value) => code = value;
  @override
  Future<List<RadioStation>> getRadioStations() =>
      (requests[code] = Completer<List<RadioStation>>()).future;
  @override
  Future<List<RadioCountry>> getCountries() async => [];
  @override
  Future<List<RadioStation>> searchStations(String query) async {
    searchCountries.add(code);
    return [];
  }

  @override
  Future<void> playStation(RadioStation station) async {
    _playback = (
      station: station,
      phase: RadioPlaybackPhase.playing,
      icyTitle: null,
    );
    _playbackChanges.add(_playback);
  }

  @override
  Future<RadioStation?> getStationById(String id) async => null;
  @override
  void dispose() => unawaited(_playbackChanges.close());
}

class OfflineBrowser extends Fake implements RadioBrowserService {
  @override
  Future<List<RadioStation>> getStationsByCountry(
    String code, {
    CancelToken? cancelToken,
  }) async {
    throw DioException(
      requestOptions: RequestOptions(),
      type: DioExceptionType.connectionError,
    );
  }
}

void main() {
  testWidgets('uses RU without a region and restores the manual choice', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final dispatcher = tester.binding.platformDispatcher;
    dispatcher.localeTestValue = const Locale('de');
    addTearDown(dispatcher.clearLocaleTestValue);

    final firstRepository = CountryRepository();
    final first = RadioProvider(
      repository: firstRepository,
      storage: StorageService(),
    );
    await tester.pump();
    await tester.pump();
    expect(first.countryCode, 'RU');
    firstRepository.requests['RU']!.complete([]);
    await tester.pump();
    await first.selectCountry('US');
    firstRepository.requests['US']!.complete([]);
    await tester.pump();
    first.dispose();

    dispatcher.localeTestValue = const Locale('de', 'DE');
    final nextRepository = CountryRepository();
    final restarted = RadioProvider(
      repository: nextRepository,
      storage: StorageService(),
    );
    addTearDown(restarted.dispose);
    await tester.pump();
    await tester.pump();
    expect(restarted.countryCode, 'US');
    expect(nextRepository.requests.keys, ['US']);
    nextRepository.requests['US']!.complete([]);
    await tester.pump();
  });

  testWidgets(
    'first launch uses device region without saving it as a manual choice',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.binding.platformDispatcher.localeTestValue = const Locale(
        'de',
        'DE',
      );
      addTearDown(tester.binding.platformDispatcher.clearLocaleTestValue);
      final repository = CountryRepository();
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      addTearDown(provider.dispose);
      await tester.pump();
      await tester.pump();
      expect(provider.countryCode, 'DE');
      expect(await StorageService().loadCountryCode(), isNull);
      repository.requests['DE']!.complete([]);
      await tester.pump();
    },
  );
  testWidgets('last country wins even when older catalog completes later', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'catalog_country_code': 'RU'});
    final repository = CountryRepository();
    final provider = RadioProvider(
      repository: repository,
      storage: StorageService(),
    );
    addTearDown(provider.dispose);
    await tester.pump();
    await tester.pump();
    expect(repository.requests.containsKey('RU'), isTrue);
    await provider.selectCountry('de');
    await provider.selectCountry('us');
    expect(provider.countryCode, 'US');
    final station = RadioStation(
      stationuuid: 'us',
      name: 'US station',
      url: 'https://example.com/us',
    );
    repository.requests['US']!.complete([station]);
    await tester.pump();
    repository.requests['RU']!.complete([]);
    repository.requests['DE']!.complete([]);
    await tester.pump();
    expect(provider.stations.single.stationuuid, 'us');
    expect(await StorageService().loadCountryCode(), 'US');
  });
  testWidgets(
    'country picker saves a selection and keeps playback controls available',
    (tester) async {
      SharedPreferences.setMockInitialValues({'catalog_country_code': 'RU'});
      final repository = CountryRepository();
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: const MaterialApp(home: MainScreen()),
        ),
      );
      await tester.pump();
      await tester.pump();
      repository.requests['RU']!.complete([]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('ru'));
      await tester.pumpAndSettle();
      expect(find.text('Выберите страну'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, 'Поиск страны'),
        'Гер',
      );
      await tester.pump();
      expect(find.text('Россия'), findsNothing);
      await tester.tap(find.text('Германия'));
      await tester.pump();
      repository.requests['DE']!.complete([]);
      await tester.pumpAndSettle();
      expect(find.text('de'), findsOneWidget);
      expect(await StorageService().loadCountryCode(), 'DE');
      await tester.pumpWidget(const SizedBox());
      provider.dispose();
    },
  );

  test('station cache keeps empty responses separate by country', () async {
    SharedPreferences.setMockInitialValues({});
    final storage = StorageService();
    final station = RadioStation(
      stationuuid: 'de',
      name: 'DE',
      url: 'https://example.com/de',
    );
    await storage.saveStationCache('catalog', 'catalog_DE', [station]);
    await storage.saveStationCache('catalog', 'catalog_US', []);
    expect(
      (await storage.loadStationCache('catalog_DE'))!.single.stationuuid,
      'de',
    );
    expect(await storage.loadStationCache('catalog_US'), isEmpty);
    expect(await storage.loadStationCache('catalog_RU'), isNull);
  });

  test(
    'offline catalog uses only the selected country cache or fallback',
    () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      final station = RadioStation(
        stationuuid: 'de',
        name: 'DE',
        url: 'https://example.com/de',
      );
      await storage.saveStationCache('catalog', 'catalog_DE', [station]);
      final repository = RadioRepositoryImpl(
        browserService: OfflineBrowser(),
        storage: storage,
      );
      repository.setCountryCode('DE');
      final cached = await repository.getRadioStationsResult();
      expect(cached.stations.single.stationuuid, 'de');
      expect(cached.source, StationSource.cache);
      expect(repository.catalogFromCache, isTrue);
      repository.setCountryCode('RU');
      final fallback = await repository.getRadioStationsResult();
      expect(
        fallback.stations.every((station) => station.countrycode == 'RU'),
        isTrue,
      );
      expect(fallback.source, StationSource.fallback);
      repository.setCountryCode('US');
      await expectLater(
        repository.getRadioStations(),
        throwsA(isA<DioException>()),
      );
    },
  );

  testWidgets(
    'changing country preserves playback and searches the new country',
    (tester) async {
      SharedPreferences.setMockInitialValues({'catalog_country_code': 'RU'});
      final repository = CountryRepository();
      final provider = RadioProvider(
        repository: repository,
        storage: StorageService(),
      );
      addTearDown(provider.dispose);
      await tester.pump();
      await tester.pump();
      final station = RadioStation(
        stationuuid: 'ru',
        name: 'Station',
        url: 'https://example.com/ru',
      );
      await provider.playStation(station);
      provider.searchController.text = 'jazz';
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(repository.searchCountries, ['RU']);
      await provider.selectCountry('DE');
      await tester.pump();
      expect(repository.searchCountries, ['RU', 'DE']);
      expect(provider.searchQuery, 'jazz');
      expect(provider.currentStation?.stationuuid, 'ru');
      repository.requests['RU']!.complete([]);
      repository.requests['DE']!.complete([]);
      await tester.pump();
    },
  );
}
