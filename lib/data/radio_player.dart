import 'dart:async';
import 'dart:developer' as developer;

import 'package:just_audio/just_audio.dart';

import 'models/radio_station.dart';

enum RadioPlaybackPhase { idle, loading, playing, buffering, paused, failed }

typedef RadioPlayback = ({
  RadioStation? station,
  RadioPlaybackPhase phase,
  String? icyTitle,
});

class PlaybackFailure {
  const PlaybackFailure(this.stationId);
  final String stationId;
}

class AudioPlayerService {
  AudioPlayerService({
    AudioPlayer Function()? playerFactory,
    this.configurePlatform,
    this.startTimeout = const Duration(seconds: 12),
    this.bufferTimeout = const Duration(seconds: 20),
  }) : _createPlayer =
           playerFactory ?? (() => AudioPlayer(handleInterruptions: false));

  final AudioPlayer Function() _createPlayer;
  final Future<void> Function(AudioPlayerService)? configurePlatform;
  Future<void>? _platformSetup;
  final Duration startTimeout;
  final Duration bufferTimeout;
  AudioPlayer? _player;
  StreamSubscription<PlayerState>? _stateSubscription;
  StreamSubscription<PlayerException>? _errorSubscription;
  StreamSubscription<IcyMetadata?>? _icySubscription;
  int _transportCommand = 0;
  String? _interruptedStationId;
  Timer? _bufferTimer;
  int _intent = 0;
  Completer<void> _intentCancelled = Completer<void>();
  int _attempt = 0;
  bool _disposed = false;
  int? _switchingIntent;
  Completer<void>? _startupError;
  Future<void>? _stopping;
  bool _started = false;
  bool _paused = false;
  String? _currentStationId;
  String? _selectedStationId;
  List<String> _candidates = [];
  final Map<String, DateTime> _recentFailures = {};
  int _candidateIndex = 0;
  final _currentStationController = StreamController<String?>.broadcast();
  final _failureController = StreamController<PlaybackFailure>.broadcast();
  final _playbackController = StreamController<RadioPlayback>.broadcast();
  RadioPlayback _playback = (
    station: null,
    phase: RadioPlaybackPhase.idle,
    icyTitle: null,
  );

  RadioPlayback get playback => _playback;
  Stream<RadioPlayback> get playbackStream => _playbackController.stream;

  Stream<String?> get currentStationStream => _currentStationController.stream;
  Stream<PlaybackFailure> get playbackFailureStream =>
      _failureController.stream;
  String? get currentStationId => _currentStationId;

  Future<void> initialize() async {
    if (_disposed || _player != null) return;
    final configure = configurePlatform;
    if (configure != null) {
      final setup = _platformSetup ??= Future<void>.sync(() => configure(this));
      try {
        await setup;
      } catch (_) {
        if (identical(_platformSetup, setup)) _platformSetup = null;
        rethrow;
      }
    }
    if (_disposed || _player != null) return;
    final player = _createPlayer();
    _player = player;
    _stateSubscription = player.playerStateStream.listen(_onState);
    _errorSubscription = player.errorStream.listen((_) => _onError());
  }

  Future<bool> playStation(
    String stationId,
    String streamUrl, {
    List<String>? candidates,
    RadioStation? station,
  }) async {
    if (_disposed) return false;
    final intent = _newIntent();
    _bufferTimer?.cancel();
    _bufferTimer = null;
    _selectedStationId = stationId;
    _interruptedStationId = null;
    _publish(
      RadioPlaybackPhase.loading,
      station:
          station ??
          RadioStation(stationuuid: stationId, name: stationId, url: streamUrl),
      clearIcy: true,
    );
    _paused = false;
    _started = false;
    _candidateIndex = 0;
    _candidates = (candidates ?? [streamUrl]).toSet().toList();
    if (_candidates.isEmpty) _candidates = [streamUrl];
    final now = DateTime.now();
    _recentFailures.removeWhere(
      (_, time) => now.difference(time) > const Duration(minutes: 2),
    );
    final healthy = _candidates.where(
      (url) => !_recentFailures.containsKey(url),
    );
    final recentlyFailed = _candidates.where(_recentFailures.containsKey);
    _candidates = [...healthy, ...recentlyFailed];
    try {
      await _preparePlayer();
      if (!_isCurrent(intent) || _paused) return false;
      return await _tryCandidates(intent, reportFailure: false);
    } catch (_) {
      if (!_isCurrent(intent) || _paused) return false;
      _publish(RadioPlaybackPhase.failed, clearIcy: true);
      rethrow;
    }
  }

  Future<void> _preparePlayer() async {
    await initialize();
    final stopping = _stopping;
    if (stopping != null) {
      await _untilCancelled(
        stopping,
        _intentCancelled.future,
      ).timeout(startTimeout);
    }
  }

  Future<bool> _tryCandidates(int intent, {required bool reportFailure}) async {
    if (_switchingIntent == intent || !_isCurrent(intent)) return false;
    _switchingIntent = intent;
    final cancelled = _intentCancelled.future;
    try {
      final player = _player!;
      while (_candidateIndex < _candidates.length && _isCurrent(intent)) {
        final url = _candidates[_candidateIndex++];
        final attempt = ++_attempt;
        final startError = Completer<void>();
        _startupError = startError;
        final startedAt = Stopwatch()..start();
        final sourceStartedAt = DateTime.now().millisecondsSinceEpoch;
        _publish(
          reportFailure
              ? RadioPlaybackPhase.buffering
              : RadioPlaybackPhase.loading,
          clearIcy: true,
        );
        _bufferTimer?.cancel();
        _bufferTimer = null;
        _started = false;
        try {
          await _untilCancelled(
            player.setUrl(url, tag: attempt),
            cancelled,
          ).timeout(startTimeout);
          if (!_isCurrent(intent) || attempt != _attempt) return false;
          if (_paused) return false;
          if (startError.isCompleted) throw StateError('Stream failed');
          _watchIcy(player, intent, attempt, sourceStartedAt);
          unawaited(
            player.play().catchError((Object error) {
              if (_isCurrent(intent) && attempt == _attempt) _onError();
            }),
          );
          final remaining = startTimeout - startedAt.elapsed;
          if (remaining <= Duration.zero) {
            throw TimeoutException('Stream start timed out');
          }
          await _waitUntilReady(player, startError, remaining, cancelled);
          if (!_isCurrent(intent) || attempt != _attempt || _paused) {
            return false;
          }
          _started = true;
          _publish(RadioPlaybackPhase.playing);
          _setCurrentStation(_selectedStationId);
          return true;
        } catch (error) {
          if (!_isCurrent(intent)) return false;
          if (_paused) return false;
          _recentFailures[url] = DateTime.now();
          developer.log(
            'Stream candidate failed',
            name: 'radio.playback',
            error: error.runtimeType,
          );
          try {
            await _untilCancelled(
              _stopPlayer(),
              cancelled,
            ).timeout(startTimeout);
          } catch (_) {}
          if (_stopping != null && _isCurrent(intent)) {
            _currentStationId = null;
            _publish(RadioPlaybackPhase.failed, clearIcy: true);
            if (reportFailure && _selectedStationId != null) {
              _failureController.add(PlaybackFailure(_selectedStationId!));
              return false;
            }
            throw StateError('Audio player is still stopping');
          }
        } finally {
          if (identical(_startupError, startError)) _startupError = null;
        }
      }
      if (_isCurrent(intent)) {
        _currentStationId = null;
        _publish(RadioPlaybackPhase.failed, clearIcy: true);
        if (reportFailure && _selectedStationId != null) {
          _failureController.add(PlaybackFailure(_selectedStationId!));
        } else {
          throw StateError('All stream candidates failed');
        }
      }
      return false;
    } finally {
      if (_switchingIntent == intent) _switchingIntent = null;
    }
  }

  Future<void> _stopPlayer() {
    if (_stopping != null) return _stopping!;
    final player = _player;
    if (player == null) return Future.value();
    late final Future<void> stop;
    stop = player.stop().whenComplete(() {
      if (identical(_stopping, stop)) _stopping = null;
    });
    return _stopping = stop;
  }

  int _newIntent() {
    if (!_intentCancelled.isCompleted) _intentCancelled.complete();
    _intentCancelled = Completer<void>();
    return ++_intent;
  }

  Future<T> _untilCancelled<T>(Future<T> operation, Future<void> cancelled) =>
      Future.any([
        operation,
        cancelled.then<T>((_) => throw StateError('Playback superseded')),
      ]);

  Future<void> _waitUntilReady(
    AudioPlayer player,
    Completer<void> startError,
    Duration timeout,
    Future<void> cancelled,
  ) async {
    final ready = Completer<void>();
    final subscription = player.playerStateStream.listen(
      (state) {
        if (state.playing &&
            state.processingState == ProcessingState.ready &&
            !ready.isCompleted) {
          ready.complete();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!ready.isCompleted) ready.completeError(error, stack);
      },
    );
    try {
      await _untilCancelled(
        Future.any([
          ready.future,
          startError.future.then((_) => throw StateError('Stream failed')),
        ]),
        cancelled,
      ).timeout(timeout);
    } finally {
      await subscription.cancel();
    }
  }

  void _watchIcy(AudioPlayer player, int intent, int attempt, int startedAt) {
    unawaited(_icySubscription?.cancel());
    _icySubscription = player.icyMetadataStream.listen((metadata) {
      final title = metadata?.info?.title?.trim();
      if (title == null ||
          title.isEmpty ||
          !_isCurrent(intent) ||
          attempt != _attempt ||
          _playback.phase == RadioPlaybackPhase.failed ||
          player.sequenceState.currentSource?.tag != attempt) {
        return;
      }
      // A newly subscribed stream can replay the previous source's metadata.
      final event = player.playbackEvent;
      if (event.updateTime.millisecondsSinceEpoch < startedAt ||
          event.icyMetadata != metadata) {
        return;
      }
      _publish(_playback.phase, icyTitle: title);
    });
  }

  void _publish(
    RadioPlaybackPhase phase, {
    RadioStation? station,
    String? icyTitle,
    bool clearIcy = false,
  }) {
    if (_disposed) return;
    final next = (
      station: phase == RadioPlaybackPhase.idle
          ? null
          : station ?? _playback.station,
      phase: phase,
      icyTitle: clearIcy ? null : icyTitle ?? _playback.icyTitle,
    );
    if (next == _playback) return;
    _playback = next;
    _playbackController.add(next);
  }

  void _onState(PlayerState state) {
    if (!_started || _paused || _switchingIntent != null || _disposed) return;
    // Some backends report playing=false while buffering without a user pause.
    if (state.processingState == ProcessingState.buffering) {
      _publish(RadioPlaybackPhase.buffering);
      final intent = _intent;
      final attempt = _attempt;
      _bufferTimer ??= Timer(bufferTimeout, () {
        _bufferTimer = null;
        if (_isCurrent(intent) && attempt == _attempt && !_paused) _onError();
      });
    } else {
      _bufferTimer?.cancel();
      _bufferTimer = null;
      if (state.processingState == ProcessingState.completed) {
        _onError();
      } else if (state.processingState == ProcessingState.ready) {
        _publish(
          state.playing
              ? RadioPlaybackPhase.playing
              : RadioPlaybackPhase.paused,
        );
      }
    }
  }

  void _onError() {
    if (_disposed || _paused) return;
    if (_switchingIntent == _intent) {
      final error = _startupError;
      if (error != null && !error.isCompleted) error.complete();
      return;
    }
    if (!_started) return;
    final intent = _intent;
    if (_candidateIndex > 0 && _candidateIndex <= _candidates.length) {
      _recentFailures[_candidates[_candidateIndex - 1]] = DateTime.now();
    }
    _started = false;
    _bufferTimer?.cancel();
    _bufferTimer = null;
    _publish(RadioPlaybackPhase.buffering, clearIcy: true);
    if (_candidateIndex >= _candidates.length) {
      unawaited(_stopPlayer().catchError((Object _) {}));
    }
    unawaited(_tryCandidates(intent, reportFailure: true));
  }

  Future<void> stop() async {
    final intent = _newIntent();
    ++_attempt;
    _bufferTimer?.cancel();
    _bufferTimer = null;
    _started = false;
    _selectedStationId = null;
    _interruptedStationId = null;
    await _stopPlayer();
    if (!_isCurrent(intent)) return;
    _publish(RadioPlaybackPhase.idle, clearIcy: true);
    _setCurrentStation(null);
  }

  Future<void> pauseStation(String stationId) {
    if (_selectedStationId != stationId || _disposed) return Future.value();
    _interruptedStationId = null;
    return _pause();
  }

  Future<void> _pause() async {
    final command = ++_transportCommand;
    _paused = true;
    _bufferTimer?.cancel();
    _bufferTimer = null;

    var intent = _intent;
    if (!_started && _switchingIntent == intent) {
      intent = _newIntent();
      if (_candidateIndex > 0) _candidateIndex--;
      await _stopPlayer();
    } else {
      try {
        await _player?.pause();
      } catch (_) {
        if (_isCurrent(intent) && command == _transportCommand) _paused = false;
        rethrow;
      }
    }
    if (_isCurrent(intent) && command == _transportCommand && _paused) {
      _publish(RadioPlaybackPhase.paused);
    }
  }

  Future<void> resumeStation(String stationId) async {
    if (_selectedStationId != stationId || _disposed) return;
    _interruptedStationId = null;
    ++_transportCommand;
    _paused = false;
    final intent = _intent;
    if (!_started) {
      _publish(RadioPlaybackPhase.loading);
      try {
        await _preparePlayer();
        if (_isCurrent(intent) && !_paused) {
          await _tryCandidates(intent, reportFailure: true);
        }
      } catch (_) {
        if (!_isCurrent(intent) || _paused) return;
        _publish(RadioPlaybackPhase.failed, clearIcy: true);
        rethrow;
      }
      return;
    }
    final attempt = _attempt;
    unawaited(
      _player!.play().catchError((Object _) {
        if (_isCurrent(intent) && attempt == _attempt) _onError();
      }),
    );
  }

  Future<void> interrupt({required bool canResume}) async {
    final stationId = _selectedStationId;
    if (stationId == null || _playback.phase == RadioPlaybackPhase.failed) {
      return;
    }
    if (!canResume) _interruptedStationId = null;
    if (_paused) return;
    _interruptedStationId = canResume ? stationId : null;
    await _pause();
  }

  Future<void> endInterruption({required bool canResume}) async {
    final stationId = _interruptedStationId;
    _interruptedStationId = null;
    if (canResume && stationId != null) await resumeStation(stationId);
  }

  bool _isCurrent(int intent) => !_disposed && _intent == intent;

  void _setCurrentStation(String? id) {
    if (_currentStationId == id || _disposed) return;
    _currentStationId = id;
    _currentStationController.add(id);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _newIntent();
    ++_attempt;
    _bufferTimer?.cancel();
    _bufferTimer = null;
    await _stateSubscription?.cancel();
    await _errorSubscription?.cancel();
    await _icySubscription?.cancel();
    await _player?.dispose();
    await _currentStationController.close();
    await _failureController.close();
    await _playbackController.close();
  }
}
