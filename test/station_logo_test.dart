import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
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
