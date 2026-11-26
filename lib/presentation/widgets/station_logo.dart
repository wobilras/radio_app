import 'dart:async';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../data/models/radio_station.dart';
import '../../data/station_logo_catalog.dart';

class StationLogo extends StatelessWidget {
  const StationLogo({super.key, required this.station, required this.fallback});

  final RadioStation station;
  final Widget fallback;

  @override
  Widget build(BuildContext context) {
    final uri = Uri.tryParse(station.favicon.trim());
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return _bundledLogo();
    }

    final ImageProvider<Object> image =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android
        ? AndroidStationLogoImage(uri)
        : NetworkImage(uri.toString());
    return Image(
      image: image,
      fit: BoxFit.cover,
      frameBuilder: (_, child, frame, _) => frame == null ? fallback : child,
      errorBuilder: (_, _, _) => _bundledLogo(),
    );
  }

  Widget _bundledLogo() {
    final asset = findBundledStationLogo(station);
    if (asset == null) return fallback;

    if (asset.endsWith('.svg')) {
      return SvgPicture.asset(
        asset,
        fit: BoxFit.contain,
        excludeFromSemantics: true,
        placeholderBuilder: (_) => fallback,
        errorBuilder: (_, _, _) => fallback,
      );
    }
    return Image.asset(
      asset,
      fit: BoxFit.contain,
      excludeFromSemantics: true,
      frameBuilder: (_, child, frame, _) => frame == null ? fallback : child,
      errorBuilder: (_, _, _) => fallback,
    );
  }
}

class AndroidStationLogoImage extends ImageProvider<AndroidStationLogoImage> {
  const AndroidStationLogoImage(this.uri, {Dio? dio}) : _client = dio;

  static final _defaultClient = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );

  final Uri uri;
  final Dio? _client;

  @override
  Future<AndroidStationLogoImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    AndroidStationLogoImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: key._decode(decode),
    scale: 1,
    debugLabel: key.uri.toString(),
  );

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    try {
      final response = await (_client ?? _defaultClient).getUri<List<int>>(
        uri,
        options: Options(responseType: ResponseType.bytes),
      );
      final body = response.data ?? const <int>[];
      final bytes = body is Uint8List ? body : Uint8List.fromList(body);
      if (response.statusCode != 200 || !_isRasterLogo(bytes)) {
        throw const FormatException('Unsupported station logo');
      }
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    }
  }

  // Check the payload, since station sites can mislabel or redirect artwork.
  static bool _isRasterLogo(Uint8List bytes) {
    if (bytes.length < 14) return false;

    final header = ByteData.sublistView(bytes);
    final magic = header.getUint32(0);
    return switch (magic) {
      // PNG signature and its required first chunk, IHDR.
      0x89504e47 =>
        bytes.length >= 33 &&
            header.getUint32(4) == 0x0d0a1a0a &&
            header.getUint32(12) == 0x49484452,
      // GIF87a / GIF89a.
      0x47494638 =>
        header.getUint16(4) == 0x3761 || header.getUint16(4) == 0x3961,
      // A WebP image is a RIFF container with a WEBP format marker.
      0x52494646 => bytes.length >= 20 && header.getUint32(8) == 0x57454250,
      _ =>
        // JPEG starts with a start-of-image marker and another marker.
        (magic & 0xffffff00) == 0xffd8ff00 ||
            // BMP has a BM signature and an in-bounds pixel-data offset.
            (header.getUint16(0) == 0x424d &&
                bytes.length >= 26 &&
                header.getUint32(10, Endian.little) >= 14 &&
                header.getUint32(10, Endian.little) < bytes.length),
    };
  }

  @override
  bool operator ==(Object other) =>
      other is AndroidStationLogoImage &&
      other.uri == uri &&
      identical(other._client, _client);

  @override
  int get hashCode => Object.hash(uri, _client);
}
