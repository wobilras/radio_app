import 'dart:typed_data';
import 'dart:convert';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/github_playlist.dart';
import 'package:radio_app/data/storage.dart';
import 'package:radio_app/data/radio_browser.dart';
import 'package:radio_app/data/radio_player.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/repositories/radio_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PlaylistAdapter implements HttpClientAdapter {
  PlaylistAdapter(this.body, {this.status = 200});
  final String body;
  final int status;
  final List<Uri> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options.uri);
    return ResponseBody.fromString(body, status);
  }

  @override
  void close({bool force = false}) {}
}

class FakeBrowser extends Fake implements RadioBrowserService {
  FakeBrowser(this.station);
  final RadioStation station;
  @override
  Future<List<RadioStation>> getStationsByCountry(
    String code, {
    CancelToken? cancelToken,
  }) async => [station];
  @override
  Future<RadioStation?> getStationById(
    String id, {
    CancelToken? cancelToken,
  }) async => null;
  @override
  void dispose() {}
  @override
  Future<void> registerStationClick(String stationUuid) async {}
}

class RecordingPlayback extends Fake implements AudioPlayerService {
  List<String>? urls;
  @override
  Future<bool> playStation(
    String stationId,
    String streamUrl, {
    List<String>? candidates,
    RadioStation? station,
  }) async {
    urls = candidates;
    return true;
  }

  @override
  Future<void> dispose() async {}
}

class BlockingAdapter implements HttpClientAdapter {
  final started = Completer<void>();
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) {
    if (!started.isCompleted) started.complete();
    return Completer<ResponseBody>().future;
  }

  @override
  void close({bool force = false}) {}
}

class ListBrowser extends Fake implements RadioBrowserService {
  ListBrowser(this.stations);
  final List<RadioStation> stations;
  @override
  Future<List<RadioStation>> getStationsByCountry(
    String code, {
    CancelToken? cancelToken,
  }) async => stations;
}

void main() {
  const uuid = '63688c44-e90b-11e8-a471-52543be04c81';
  const playlist =
      '\uFEFF#EXTM3U\r\n'
      '# 72FM: https://72fm.com/station/$uuid?source=m3u\r\n'
      '#EXTINF:-1 tvg-logo="https://example.com/a,b" group-title="Россия" radio="true",РАДИО ВАНЯ\r\n'
      'https://radio.example.com/live?token=one\r\n';

  test('parses UUID, UTF-8 and attributes in the real record order', () {
    final entry = GithubPlaylist.parse(playlist).single;
    expect(entry.stationId, uuid);
    expect(entry.url, 'https://radio.example.com/live?token=one');
  });

  test(
    'does not carry UUID across malformed records and rejects local URLs',
    () {
      final entries = GithubPlaylist.parse('''#EXTM3U
# 72FM: https://72fm.com/station/$uuid?source=m3u
#EXTINF:-1,broken
http://127.0.0.1/stream
#EXTINF:-1,valid
https://station.example/live
''');
      expect(entries.single.stationId, isNull);
      expect(GithubPlaylist.isPublicStream('http://192.168.1.1/live'), isFalse);
      expect(
        GithubPlaylist.isPublicStream('https://user:pass@station.example/live'),
        isFalse,
      );
      expect(GithubPlaylist.isPublicStream('http://[::1]/live'), isFalse);
    },
  );

  test(
    'loads country playlist and reuses the cached successful result',
    () async {
      SharedPreferences.setMockInitialValues({});
      final adapter = PlaylistAdapter(playlist);
      final service = GithubPlaylist(
        dio: Dio()..httpClientAdapter = adapter,
        storage: StorageService(),
      );
      expect((await service.load('RU')).single.stationId, uuid);
      expect((await service.load('RU')).single.stationId, uuid);
      expect(adapter.requests, hasLength(1));
      expect(
        adapter.requests.single.path,
        '/AlonDrilich/radio-playlists/main/countries/ru.m3u',
      );
    },
  );

  test(
    'catalog returns while GitHub is pending and country change cancels it',
    () async {
      SharedPreferences.setMockInitialValues({});
      final station = RadioStation(
        stationuuid: uuid,
        name: 'Station',
        url: 'https://radio.example.com/primary',
        countrycode: 'RU',
      );
      final adapter = BlockingAdapter();
      final service = GithubPlaylist(
        dio: Dio()..httpClientAdapter = adapter,
        storage: StorageService(),
      );
      final repository = RadioRepositoryImpl(
        browserService: FakeBrowser(station),
        playlistService: service,
      );
      repository.setCountryCode('RU');
      await adapter.started.future;
      expect((await repository.getRadioStations()).single, station);
      repository.setCountryCode('DE');
      expect(
        repository.candidatesForStation(station).single.source,
        'radio_browser',
      );
      repository.dispose();
    },
  );

  test('keeps an expired cache when GitHub returns 404', () async {
    SharedPreferences.setMockInitialValues({
      'github_playlist_RU': jsonEncode({
        'version': 1,
        'updated': 1,
        'data': jsonEncode([
          {'id': uuid, 'url': 'https://radio.example.com/live'},
        ]),
      }),
    });
    final adapter = PlaylistAdapter('', status: 404);
    final service = GithubPlaylist(
      dio: Dio()..httpClientAdapter = adapter,
      storage: StorageService(),
    );
    expect((await service.load('RU')).single.stationId, uuid);
    expect((await service.load('RU')).single.stationId, uuid);
    expect(adapter.requests, hasLength(1));
  });

  test('cancels a pending download without saving a result', () async {
    SharedPreferences.setMockInitialValues({});
    final adapter = BlockingAdapter();
    final service = GithubPlaylist(
      dio: Dio()..httpClientAdapter = adapter,
      storage: StorageService(),
    );
    final token = CancelToken();
    final result = service.load('RU', cancelToken: token);
    await adapter.started.future;
    token.cancel();
    expect(await result, isEmpty);
    expect(await StorageService().loadPlaylistCache('RU'), isNull);
  });

  test('rejects oversized files without replacing a previous cache', () async {
    SharedPreferences.setMockInitialValues({
      'github_playlist_RU': jsonEncode({
        'version': 1,
        'updated': 1,
        'data': jsonEncode([
          {'id': uuid, 'url': 'https://radio.example.com/live'},
        ]),
      }),
    });
    final service = GithubPlaylist(
      dio: Dio()
        ..httpClientAdapter = PlaylistAdapter(
          'x' * (GithubPlaylist.maxBytes + 1),
        ),
      storage: StorageService(),
    );
    expect((await service.load('RU')).single.stationId, uuid);
  });

  test('passes the catalog stream unchanged on Windows', () async {
    final station = RadioStation(
      stationuuid: uuid,
      name: 'Station',
      url: 'https://radio.example.com/live',
    );
    final playback = RecordingPlayback();
    final repository = RadioRepositoryImpl(
      browserService: FakeBrowser(station),
      audioService: playback,
    );
    addTearDown(repository.dispose);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await repository.playStation(station);
    expect(playback.urls, [station.url]);
  });

  test('repository enriches matching UUID without delaying catalog', () async {
    SharedPreferences.setMockInitialValues({});
    final station = RadioStation(
      stationuuid: uuid,
      name: 'Station',
      url: 'https://radio.example.com/primary',
      countrycode: 'RU',
    );
    final service = GithubPlaylist(
      dio: Dio()..httpClientAdapter = PlaylistAdapter(playlist),
      storage: StorageService(),
    );
    final playback = RecordingPlayback();
    final repository = RadioRepositoryImpl(
      browserService: FakeBrowser(station),
      playlistService: service,
      audioService: playback,
    );
    repository.setCountryCode('RU');
    expect((await repository.getRadioStations()).single, station);
    for (
      var i = 0;
      i < 20 && repository.candidatesForStation(station).length < 2;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final candidates = repository.candidatesForStation(station);
    expect(candidates.map((candidate) => candidate.url), [
      'https://radio.example.com/live?token=one',
      station.url,
    ]);
    await repository.playStation(station);
    expect(playback.urls, [
      'https://radio.example.com/live?token=one',
      station.url,
    ]);
  });

  test(
    'a shared URL without UUID is not assigned to an ambiguous station',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = RadioStation(
        stationuuid: 'one',
        name: 'One',
        url: 'https://radio.example.com/live',
        countrycode: 'RU',
      );
      final second = RadioStation(
        stationuuid: 'two',
        name: 'Two',
        url: first.url,
        countrycode: 'RU',
      );
      final adapter = PlaylistAdapter(
        '#EXTM3U\n#EXTINF:-1,Radio\nhttps://radio.example.com/live\n',
      );
      final service = GithubPlaylist(
        dio: Dio()..httpClientAdapter = adapter,
        storage: StorageService(),
      );
      final repository = RadioRepositoryImpl(
        browserService: ListBrowser([first, second]),
        playlistService: service,
      );
      repository.setCountryCode('RU');
      await repository.getRadioStations();
      for (var i = 0; i < 20 && adapter.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        repository.candidatesForStation(first).single.source,
        'radio_browser',
      );
    },
  );
}
