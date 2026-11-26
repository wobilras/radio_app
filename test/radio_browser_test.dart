import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/radio_browser.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final FutureOr<ResponseBody> Function(RequestOptions) respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) async => respond(options);

  @override
  void close({bool force = false}) {}
}

Dio makeDio(FutureOr<ResponseBody> Function(RequestOptions) respond) {
  final dio = Dio()..httpClientAdapter = _Adapter(respond);
  addTearDown(dio.close);
  return dio;
}

void main() {
  final mirrors = [
    Uri.https('first.example.test'),
    Uri.https('second.example.test'),
  ];

  test(
    'fails over on server failure and keeps the successful mirror',
    () async {
      final requests = <Uri>[];
      final browser = RadioBrowserService(
        mirrors: mirrors,
        dio: makeDio((request) async {
          requests.add(request.uri);
          return request.uri.host == mirrors.first.host
              ? ResponseBody.fromString('', 503)
              : ResponseBody.fromString('[]', 200);
        }),
      );
      addTearDown(browser.dispose);
      await browser.searchStations(name: 'jazz & blues');
      await browser.getStationsByCountry('RU');
      expect(requests.map((uri) => uri.host), [
        mirrors.first.host,
        mirrors.last.host,
        mirrors.last.host,
      ]);
      expect(requests.first.queryParameters['name'], 'jazz & blues');
    },
  );

  test(
    'does not retry an invalid request and bounds temporary failures',
    () async {
      var calls = 0;
      var status = 400;
      final browser = RadioBrowserService(
        mirrors: mirrors,
        dio: makeDio((_) async {
          calls++;
          return ResponseBody.fromString('', status);
        }),
      );
      addTearDown(browser.dispose);
      await expectLater(
        browser.getStationsByCountry('RU'),
        throwsA(isA<DioException>()),
      );
      expect(calls, 1);
      status = 503;
      await expectLater(
        browser.getStationsByCountry('RU'),
        throwsA(isA<DioException>()),
      );
      expect(calls, 3);
    },
  );

  test('per-operation timeout advances past an unresponsive mirror', () async {
    var calls = 0;
    final browser = RadioBrowserService(
      mirrors: mirrors,
      attemptTimeout: const Duration(milliseconds: 10),
      dio: makeDio((_) async {
        if (++calls == 1) return Completer<ResponseBody>().future;
        return ResponseBody.fromString('[]', 200);
      }),
    );
    addTearDown(browser.dispose);
    expect(await browser.getStationsByCountry('RU'), isEmpty);
    expect(calls, 2);
  });

  test(
    'decodes UTF-8 and keeps valid unique stations from a mixed response',
    () async {
      final entry = {
        'stationuuid': 'one',
        'name': '\u0420\u0430\u0434\u0438\u043e',
        'url_resolved': '',
        'url': 'https://example.test/live',
        'bitrate': '128',
      };
      final browser = RadioBrowserService(
        mirrors: mirrors,
        dio: makeDio(
          (_) async => ResponseBody.fromBytes(
            utf8.encode(
              jsonEncode([
                42,
                {...entry, 'stationuuid': ''},
                entry,
                entry,
              ]),
            ),
            200,
          ),
        ),
      );
      addTearDown(browser.dispose);
      final result = (await browser.getStationsByCountry('RU')).single;
      expect(result.name, '\u0420\u0430\u0434\u0438\u043e');
      expect(result.url, entry['url']);
      expect(result.bitrate, 128);
    },
  );

  test(
    'reports an invalid response shape without attempting another mirror',
    () async {
      var requests = 0;
      final browser = RadioBrowserService(
        mirrors: mirrors,
        dio: makeDio((_) async {
          requests++;
          return ResponseBody.fromString('{}', 200);
        }),
      );
      addTearDown(browser.dispose);
      await expectLater(
        browser.getStationsByCountry('RU'),
        throwsFormatException,
      );
      expect(requests, 1);
    },
  );

  test(
    'TLS handshake failures fall back and do not escape click analytics',
    () async {
      var requests = 0;
      final browser = RadioBrowserService(
        mirrors: mirrors,
        dio: makeDio((request) async {
          requests++;
          if (request.uri.host == mirrors.first.host ||
              request.uri.pathSegments.contains('url')) {
            throw const HandshakeException('test TLS failure');
          }
          return ResponseBody.fromString('[]', 200);
        }),
      );
      addTearDown(browser.dispose);
      expect(await browser.getStationsByCountry('RU'), isEmpty);
      await browser.registerStationClick('a');
      expect(requests, 3);
    },
  );
  test('cancels an in-flight search without trying another mirror', () async {
    final started = Completer<void>();
    var calls = 0;
    final browser = RadioBrowserService(
      mirrors: mirrors,
      dio: makeDio((_) async {
        calls++;
        started.complete();
        return Completer<ResponseBody>().future;
      }),
    );
    addTearDown(browser.dispose);
    final token = CancelToken();
    final search = browser.searchStations(name: 'radio', cancelToken: token);
    final result = expectLater(
      search,
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    await started.future;
    token.cancel();
    await result;
    expect(calls, 1);
  });

  test(
    'discovery caches valid radio browser hosts and ignores invalid hosts',
    () async {
      SharedPreferences.setMockInitialValues({});
      final browser = RadioBrowserService(
        dio: makeDio((request) async {
          expect(request.uri.path, '/json/servers');
          return ResponseBody.fromString(
            jsonEncode([
              {'name': 'new.api.radio-browser.info'},
              {'name': 'evil.example'},
              {'name': 'good.api.radio-browser.info:443'},
            ]),
            200,
          );
        }),
      );
      addTearDown(browser.dispose);
      await browser.refreshServers();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('radio_browser_mirrors'), [
        'new.api.radio-browser.info',
      ]);
      expect(prefs.getInt('radio_browser_mirrors_updated'), isNotNull);
    },
  );
  test('catalog can load while discovery is stalled and then fails', () async {
    SharedPreferences.setMockInitialValues({});
    final stalled = Completer<ResponseBody>();
    var discoveries = 0;
    final browser = RadioBrowserService(
      dio: makeDio((request) {
        if (request.uri.path == '/json/servers') {
          discoveries++;
          if (discoveries == 1) return stalled.future;
          return ResponseBody.fromString('', 503);
        }
        expect(request.uri.path, '/json/stations/bycountrycodeexact/DE');
        return ResponseBody.fromString('[]', 200);
      }),
    );
    addTearDown(browser.dispose);

    expect(await browser.getStationsByCountry('DE'), isEmpty);
    expect(discoveries, 1);
    final discovery = browser.refreshServers();
    stalled.complete(ResponseBody.fromString('', 503));
    await discovery;
    expect(discoveries, 2);
    expect(await browser.getStationsByCountry('DE'), isEmpty);
  });

  test('cached last working mirror is used before defaults', () async {
    SharedPreferences.setMockInitialValues({
      'radio_browser_last_mirror': 'saved.api.radio-browser.info',
      'radio_browser_mirrors_updated': DateTime.now().millisecondsSinceEpoch,
    });
    final hosts = <String>[];
    final browser = RadioBrowserService(
      dio: makeDio((request) async {
        hosts.add(request.uri.host);
        return ResponseBody.fromString('[]', 200);
      }),
    );
    addTearDown(browser.dispose);
    await browser.getStationsByCountry('RU');
    expect(hosts, ['saved.api.radio-browser.info']);
  });

  test('HTTP 429 with Retry-After avoids the limited mirror', () async {
    var calls = 0;
    final adapter = _RateLimitAdapter();
    final browser = RadioBrowserService(
      mirrors: mirrors,
      dio: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(browser.dispose);
    await browser.getStationsByCountry('RU');
    await browser.getStationsByCountry('RU');
    calls = adapter.hosts.where((host) => host == mirrors.first.host).length;
    expect(calls, 1);
  });
  test('country catalog and search use the selected ISO code', () async {
    final requests = <Uri>[];
    final browser = RadioBrowserService(
      mirrors: mirrors,
      dio: makeDio((request) async {
        requests.add(request.uri);
        return ResponseBody.fromString('[]', 200);
      }),
    );
    addTearDown(browser.dispose);
    await browser.getStationsByCountry('DE');
    await browser.searchStations(name: 'jazz', countryCode: 'DE');
    expect(requests.first.path, '/json/stations/bycountrycodeexact/DE');
    expect(requests.first.queryParameters, {
      'limit': '100',
      'order': 'votes',
      'reverse': 'true',
    });
    expect(requests.last.queryParameters['countrycode'], 'DE');
    expect(requests.last.queryParameters['name'], 'jazz');
  });
}

class _RateLimitAdapter implements HttpClientAdapter {
  final hosts = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) async {
    hosts.add(options.uri.host);
    if (hosts.length == 1) {
      return ResponseBody.fromString(
        '',
        429,
        headers: {
          'retry-after': ['60'],
        },
      );
    }
    return ResponseBody.fromString('[]', 200);
  }

  @override
  void close({bool force = false}) {}
}
