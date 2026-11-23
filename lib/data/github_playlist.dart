import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import 'storage.dart';

class PlaylistEntry {
  const PlaylistEntry({required this.url, this.stationId});
  final String url;
  final String? stationId;
}

class GithubPlaylist {
  GithubPlaylist({required this.dio, required this.storage});

  final Dio dio;
  final StorageService storage;
  final Map<String, ({Future<List<PlaylistEntry>> future, CancelToken? token})>
  _pending = {};
  final Map<String, DateTime> _missing = {};
  final Map<String, DateTime> _retryAfter = {};
  Future<void> _cacheWrites = Future.value();
  static const maxBytes = 2 * 1024 * 1024;
  static const maxCacheBytes = 512 * 1024;

  Future<List<PlaylistEntry>> load(String country, {CancelToken? cancelToken}) {
    final code = country.toUpperCase();
    if (!RegExp(r'^[A-Z]{2}$').hasMatch(code)) {
      throw ArgumentError.value(country, 'country');
    }
    final pending = _pending[code];
    if (pending != null && !(pending.token?.isCancelled ?? false)) {
      return pending.future;
    }
    late final Future<List<PlaylistEntry>> request;
    request = _load(code, cancelToken).whenComplete(() {
      if (identical(_pending[code]?.future, request)) _pending.remove(code);
    });
    _pending[code] = (future: request, token: cancelToken);
    return request;
  }

  Future<List<PlaylistEntry>> _load(String code, CancelToken? token) async {
    final saved = await readCache(code);
    final cached = saved?.entries ?? <PlaylistEntry>[];
    final updated = saved?.updated;
    if (updated != null &&
        DateTime.now().difference(updated) < const Duration(hours: 24)) {
      return cached;
    }
    try {
      _missing[code] ??=
          await storage.loadMissingPlaylistUntil(code) ??
          DateTime.fromMillisecondsSinceEpoch(0);
    } catch (_) {}
    if (_missing[code]?.isAfter(DateTime.now()) ?? false) return cached;
    if (_retryAfter[code]?.isAfter(DateTime.now()) ?? false) return cached;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (token?.isCancelled ?? false) return cached;
      final attemptToken = CancelToken();
      var active = true;
      if (token != null) {
        token.whenCancel.then((_) {
          if (active && !attemptToken.isCancelled) attemptToken.cancel();
        });
      }
      final timer = Timer(
        const Duration(seconds: 20),
        () => attemptToken.cancel('Timeout'),
      );
      try {
        final response = await dio.get<ResponseBody>(
          'https://raw.githubusercontent.com/AlonDrilich/radio-playlists/main/countries/${code.toLowerCase()}.m3u',
          cancelToken: attemptToken,
          options: Options(
            responseType: ResponseType.stream,
            receiveTimeout: const Duration(seconds: 15),
          ),
        );
        final declared = int.tryParse(
          response.headers.value('content-length') ?? '',
        );
        if (declared != null && declared > maxBytes) {
          throw const FormatException('Playlist too large');
        }
        final bytes = <int>[];
        await for (final chunk in response.data!.stream.timeout(
          const Duration(seconds: 15),
        )) {
          if (bytes.length + chunk.length > maxBytes) {
            throw const FormatException('Playlist too large');
          }
          bytes.addAll(chunk);
        }
        final entries = parse(utf8.decode(bytes));
        final data = jsonEncode(
          entries
              .map(
                (entry) => {
                  'url': entry.url,
                  if (entry.stationId != null) 'id': entry.stationId,
                },
              )
              .toList(),
        );
        if (utf8.encode(data).length > maxCacheBytes) {
          throw const FormatException('Playlist index too large');
        }
        if (!(token?.isCancelled ?? false)) {
          _cacheWrites = _cacheWrites
              .then((_) async {
                if (!(token?.isCancelled ?? false)) {
                  await storage.savePlaylistCache(code, data);
                  await storage.clearMissingPlaylist(code);
                  _missing.remove(code);
                }
              })
              .catchError((Object _) {});
          await _cacheWrites;
          return entries;
        }
        return cached;
      } on DioException catch (error) {
        if (error.type == DioExceptionType.cancel) return cached;
        final status = error.response?.statusCode;
        if (status == 404) {
          if (token?.isCancelled ?? false) return cached;
          _missing[code] = DateTime.now().add(const Duration(hours: 1));
          try {
            await storage.saveMissingPlaylistUntil(code, _missing[code]!);
          } catch (_) {}
          return cached;
        }
        if (status != null && status < 500 && status != 408 && status != 429) {
          return cached;
        }
        if (status == 429) {
          final header =
              error.response?.headers.value('retry-after')?.trim() ?? '';
          final seconds = int.tryParse(header);
          if (seconds != null && seconds > 0) {
            _retryAfter[code] = DateTime.now().add(
              Duration(seconds: seconds.clamp(1, 86400)),
            );
            return cached;
          }
          final date = _retryAfterDate(header);
          if (date != null && date.isAfter(DateTime.now())) {
            _retryAfter[code] = date;
            return cached;
          }
        }
      } on TimeoutException {
        return cached;
      } on FormatException {
        return cached;
      } catch (_) {
        return cached;
      } finally {
        active = false;
        timer.cancel();
      }
    }
    return cached;
  }

  DateTime? _retryAfterDate(String value) {
    final match = RegExp(
      r'^[A-Za-z]{3}, (\d{2}) ([A-Za-z]{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
    ).firstMatch(value);
    if (match == null) return null;
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final month = months.indexOf(match[2]!);
    if (month < 0) return null;
    return DateTime.utc(
      int.parse(match[3]!),
      month + 1,
      int.parse(match[1]!),
      int.parse(match[4]!),
      int.parse(match[5]!),
      int.parse(match[6]!),
    );
  }

  Future<({List<PlaylistEntry> entries, DateTime updated})?> readCache(
    String code,
  ) async {
    try {
      final saved = await storage.loadPlaylistCache(code);
      if (saved != null) {
        if (utf8.encode(saved.data).length > maxCacheBytes) {
          throw const FormatException('Playlist index too large');
        }
        final data = jsonDecode(saved.data);
        if (data is List) {
          final cached = data
              .whereType<Map<String, dynamic>>()
              .map(
                (item) => PlaylistEntry(
                  url: item['url'] as String,
                  stationId: item['id'] as String?,
                ),
              )
              .where(
                (item) =>
                    isPublicStream(item.url) &&
                    (item.stationId == null ||
                        RegExp(
                          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
                        ).hasMatch(item.stationId!)),
              )
              .toList();
          if (data.isNotEmpty && cached.isEmpty) {
            throw const FormatException('Invalid playlist index');
          }
          return (entries: cached, updated: saved.updated);
        }
      }
    } catch (_) {}
    return null;
  }

  static List<PlaylistEntry> parse(String text) {
    final lines = const LineSplitter().convert(
      text.replaceFirst(RegExp(r'^\uFEFF'), ''),
    );
    if (lines.isEmpty || lines.first.trim() != '#EXTM3U') {
      throw const FormatException('Invalid M3U');
    }
    final entries = <PlaylistEntry>[];
    String? id;
    var hasInfo = false;
    var invalid = 0;
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    );
    for (final raw in lines.skip(1)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('# 72FM:')) {
        id = null;
        hasInfo = false;
        final uri = Uri.tryParse(line.substring('# 72FM:'.length).trim());
        if (uri != null &&
            uri.host.toLowerCase() == '72fm.com' &&
            uri.pathSegments.length == 2 &&
            uri.pathSegments.first == 'station') {
          final value = uri.pathSegments.last.toLowerCase();
          if (uuid.hasMatch(value)) id = value;
        }
      } else if (line.startsWith('#EXTINF:')) {
        if (hasInfo) id = null;
        hasInfo = true;
      } else if (!line.startsWith('#')) {
        if (hasInfo && isPublicStream(line)) {
          entries.add(PlaylistEntry(url: line, stationId: id));
        } else {
          invalid++;
        }
        id = null;
        hasInfo = false;
      }
    }
    if (entries.isEmpty && invalid > 0) {
      throw const FormatException('No valid playlist entries');
    }
    return entries;
  }

  static bool isPublicStream(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.host.endsWith('.') ||
        uri.host.toLowerCase() == 'localhost' ||
        uri.host.toLowerCase().endsWith('.localhost') ||
        uri.host.toLowerCase().endsWith('.local') ||
        uri.host.toLowerCase().endsWith('.internal') ||
        uri.host.toLowerCase().endsWith('.lan') ||
        uri.host.toLowerCase().endsWith('.home')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host.contains(':')) {
      if (host == '::' ||
          host == '::1' ||
          host.startsWith('fc') ||
          host.startsWith('fd') ||
          RegExp(r'^fe[89ab]').hasMatch(host) ||
          host.startsWith('::ffff:')) {
        return false;
      }
      return true;
    }
    if (RegExp(r'^[0-9.]+$').hasMatch(host)) {
      final parts = host.split('.');
      if (parts.length != 4) return false;
      final numbers = parts.map(int.tryParse).toList();
      if (numbers.any(
        (number) => number == null || number < 0 || number > 255,
      )) {
        return false;
      }
      final a = numbers[0]!;
      final b = numbers[1]!;
      return a != 0 &&
          a != 10 &&
          a != 127 &&
          a < 224 &&
          !(a == 169 && b == 254) &&
          !(a == 172 && b >= 16 && b <= 31) &&
          !(a == 192 && b == 168) &&
          !(a == 100 && b >= 64 && b <= 127);
    }
    return host.contains('.') &&
        host
            .split('.')
            .every(
              (label) =>
                  label.length <= 63 &&
                  RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
            );
  }
}
