import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/presentation/widgets/radio_station_tile.dart';
import 'package:radio_app/presentation/widgets/station_logo.dart';

class _LogoResponse implements HttpClientAdapter {
  _LogoResponse(this.bytes, this.contentType);

  final List<int> bytes;
  final String contentType;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromBytes(
    bytes,
    200,
    headers: {
      Headers.contentTypeHeader: [contentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('all available station logo files are bundled and decode', () async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    final paths = manifest.listAssets().where(_isStationLogoAsset);
    final files = Directory('assets/station_logos')
        .listSync()
        .whereType<File>()
        .map((file) => 'assets/station_logos/${file.uri.pathSegments.last}')
        .where(_isStationLogoAsset);
    expect(paths, unorderedEquals(files));
    for (final path in paths) {
      if (path.endsWith('.svg')) {
        final picture = await vg.loadPicture(SvgAssetLoader(path), null);
        expect(picture.size.isEmpty, isFalse, reason: path);
        picture.picture.dispose();
      } else {
        final data = await rootBundle.load(path);
        final codec = await ui.instantiateImageCodec(
          Uint8List.sublistView(data),
        );
        final frame = await codec.getNextFrame();
        expect(frame.image.width, greaterThan(0), reason: path);
        frame.image.dispose();
        codec.dispose();
      }
    }
  });

  Widget logo(String name, {String favicon = '', AssetBundle? bundle}) {
    final content = Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox.square(
          dimension: 48,
          child: StationLogo(
            station: RadioStation(
              stationuuid: 'station',
              name: name,
              url: 'https://example.test/radio',
              countrycode: 'RU',
              favicon: favicon,
            ),
            fallback: const Text('station placeholder'),
          ),
        ),
      ),
    );
    return DefaultAssetBundle(
      bundle: bundle ?? _testLogoBundle,
      child: content,
    );
  }

  testWidgets('falls back to a bundled vector for an empty or invalid URL', (
    tester,
  ) async {
    await tester.pumpWidget(logo('Радио Ваня Санкт-Петербург 90.6 FM'));
    expect(find.byType(SvgPicture), findsOneWidget);
    expect(tester.getSize(find.byType(SvgPicture)), const Size(48, 48));

    await tester.pumpWidget(logo('Радио Ваня', favicon: 'file:///logo.svg'));
    expect(find.byType(SvgPicture), findsOneWidget);
  });

  testWidgets('uses the two different bundled DFM channel logos', (
    tester,
  ) async {
    for (final (name, file) in [
      ('DFM Дискач 90-х', 'dfm_diskach_90s.webp'),
      ('DFM Russian Dance', 'dfm_russian_dance.webp'),
    ]) {
      await tester.pumpWidget(logo(name));
      final image = tester.widget<Image>(find.byType(Image));
      expect(image.image, AssetImage('assets/station_logos/$file'));
    }
  });

  testWidgets('a wide vector keeps the full artwork area in the card', (
    tester,
  ) async {
    await tester.pumpWidget(
      DefaultAssetBundle(
        bundle: _testLogoBundle,
        child: MaterialApp(
          home: Center(
            child: SizedBox(
              width: 240,
              height: 300,
              child: RadioStationTile(
                station: RadioStation(
                  stationuuid: 'station',
                  name: 'Радио Ваня',
                  url: 'https://example.test/radio',
                  countrycode: 'RU',
                ),
                isPlaying: false,
                isFavorite: false,
                onTap: () {},
                onFavoriteToggle: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SvgPicture)), const Size(240, 180));
  });

  testWidgets('uses the placeholder when there is no logo or the asset fails', (
    tester,
  ) async {
    await tester.pumpWidget(logo('Старый Маяк'));
    expect(find.text('station placeholder'), findsOneWidget);

    await tester.pumpWidget(logo('Радио Ваня', bundle: _MissingLogoBundle()));
    await tester.pumpAndSettle();
    expect(find.text('station placeholder'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps a working online channel image ahead of its local brand', (
    tester,
  ) async {
    const url = 'https://example.test/bossa-nova.gif';
    await _withLogoNetwork(
      (_) async => _LogoHttpResponse(
        HttpStatus.ok,
        base64Decode(
          'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
        ),
      ),
      () async {
        await tester.runAsync(() async {
          await tester.pumpWidget(
            logo('Radio Monte Carlo - Bossa Nova', favicon: url),
          );
          await precacheImage(
            const NetworkImage(url),
            tester.element(find.byType(StationLogo)),
          );
        });
        await tester.pumpAndSettle();
        expect(find.byType(SvgPicture), findsNothing);
        expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
      },
    );
  });

  testWidgets('uses the bundled logo after an HTTP failure', (tester) async {
    final pending = Completer<_LogoHttpResponse>();
    await _withLogoNetwork((_) => pending.future, () async {
      await tester.pumpWidget(
        logo('Радио Ваня', favicon: 'https://example.test/unavailable.png'),
      );
      expect(find.text('station placeholder'), findsOneWidget);

      pending.complete(_LogoHttpResponse(HttpStatus.notFound, []));
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsOneWidget);
    });
  });

  testWidgets('a late failed request cannot replace a new station logo', (
    tester,
  ) async {
    final pending = Completer<_LogoHttpResponse>();
    await _withLogoNetwork((_) => pending.future, () async {
      await tester.pumpWidget(
        logo('Радио Ваня', favicon: 'https://example.test/old-station.png'),
      );
      await tester.pumpWidget(logo('DFM'));
      pending.complete(_LogoHttpResponse(HttpStatus.notFound, []));
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsNothing);
      final image = tester.widget<Image>(find.byType(Image));
      expect(image.image, const AssetImage('assets/station_logos/dfm.webp'));
    });
  });

  Future<Object> load(
    List<int> bytes,
    String contentType,
    ImageDecoderCallback decode,
  ) async {
    final dio = Dio()..httpClientAdapter = _LogoResponse(bytes, contentType);
    addTearDown(dio.close);
    final image = AndroidStationLogoImage(
      Uri.parse('https://example.test/logo.png'),
      dio: dio,
    );
    final result = Completer<Object>();
    final stream = image.loadImage(image, decode);
    final listener = ImageStreamListener((frame, _) {
      frame.dispose();
      result.complete('decoded');
    }, onError: (error, _) => result.complete(error));
    stream.addListener(listener);
    try {
      return await result.future;
    } finally {
      stream.removeListener(listener);
    }
  }

  test(
    'does not send a successful HTML or text response to the decoder',
    () async {
      for (final (body, mime) in [
        ('<!DOCTYPE html><title>Radio</title>', 'image/png'),
        ('you should use another address', 'image/x-icon'),
        ('<svg viewBox="0 0 10 10"></svg>', 'image/svg+xml'),
      ]) {
        final error = await load(utf8.encode(body), mime, (
          buffer, {
          getTargetSize,
        }) async {
          buffer.dispose();
          fail('Unexpected native decode for $mime');
        });
        expect(error, isA<FormatException>());
      }
    },
  );

  test(
    'decodes a valid raster logo even when the server mislabels it',
    () async {
      final gif = base64Decode(
        'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
      );
      final result = await load(
        gif,
        'image/png',
        PaintingBinding.instance.instantiateImageCodecWithSize,
      );
      expect(result, 'decoded');
    },
  );
}

Future<void> _withLogoNetwork(
  Future<_LogoHttpResponse> Function(Uri) response,
  Future<void> Function() verify,
) async {
  final previousPlatform = debugDefaultTargetPlatformOverride;
  final previousProvider = debugNetworkImageHttpClientProvider;
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  debugNetworkImageHttpClientProvider = () => _LogoHttpClient(response);
  try {
    await verify();
  } finally {
    debugDefaultTargetPlatformOverride = previousPlatform;
    debugNetworkImageHttpClientProvider = previousProvider;
  }
}

bool _isStationLogoAsset(String path) =>
    path.startsWith('assets/station_logos/') &&
    (path.endsWith('.svg') || path.endsWith('.webp') || path.endsWith('.png'));

final _testLogoBundle = _TestLogoBundle();

class _TestLogoBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    if (!_isStationLogoAsset(key)) return rootBundle.load(key);
    final bytes = key.endsWith('.svg')
        ? utf8.encode(
            '<svg viewBox="0 0 265 162" xmlns="http://www.w3.org/2000/svg">'
            '<rect width="265" height="162" fill="red"/></svg>',
          )
        : base64Decode(
            'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7',
          );
    return ByteData.sublistView(Uint8List.fromList(bytes));
  }
}

class _MissingLogoBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async => throw StateError('Missing $key');
}

class _LogoHttpClient implements HttpClient {
  _LogoHttpClient(this.response);

  final Future<_LogoHttpResponse> Function(Uri) response;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _LogoHttpRequest(response(url));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LogoHttpRequest implements HttpClientRequest {
  _LogoHttpRequest(this.response);

  final Future<_LogoHttpResponse> response;

  @override
  Future<HttpClientResponse> close() => response;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LogoHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _LogoHttpResponse(this.statusCode, this.bytes);

  @override
  final int statusCode;
  final List<int> bytes;

  @override
  int get contentLength => bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
