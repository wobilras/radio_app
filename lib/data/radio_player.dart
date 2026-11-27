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

class AudioPlayerService {
  AudioPlayerService({
    AudioPlayer Function()? playerFactory,
    this.configurePlatform,
    this.requestAudioFocus,
    this.retryDelays = const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 20),
      Duration(seconds: 30),
      Duration(seconds: 30),
      Duration(seconds: 30),
      Duration(seconds: 30),
    ],
    this.startTimeout = const Duration(seconds: 12),
    this.bufferTimeout = const Duration(seconds: 20),
  }) : _createPlayer =
           playerFactory ?? (() => AudioPlayer(handleInterruptions: false));

  final AudioPlayer Function() _createPlayer;
  final Future<void> Function(AudioPlayerService)? configurePlatform;
  final Future<bool> Function()? requestAudioFocus;
  final List<Duration> retryDelays;
  Future<void>? _platformSetup;
  final Duration startTimeout;
  final Duration bufferTimeout;
  AudioPlayer? _player;
  StreamSubscription<PlayerState>? _stateSubscription;
  StreamSubscription<PlayerException>? _errorSubscription;
  StreamSubscription<IcyMetadata?>? _icySubscription;
  int _transportCommand = 0;
  String? _interruptedStationId;
  bool _focusInterrupted = false;
  Future<void>? _focusPause;
  Timer? _retryTimer;
  int _retryIndex = 0;
  Stopwatch? _playingFor;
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
  String? _selectedStationId;
  List<String> _candidates = [];
  final Map<String, DateTime> _recentFailures = {};
  int _candidateIndex = 0;
  final _playbackController = StreamController<RadioPlayback>.broadcast();
  RadioPlayback _playback = (
    station: null,
    phase: RadioPlaybackPhase.idle,
    icyTitle: null,
  );

  RadioPlayback get playback => _playback;
  Stream<RadioPlayback> get playbackStream => _playbackController.stream;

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
    _retryIndex = 0;
    _interruptedStationId = _focusInterrupted ? stationId : null;
    _publish(
      _focusInterrupted
          ? RadioPlaybackPhase.paused
          : RadioPlaybackPhase.loading,
      station:
          station ??
          RadioStation(stationuuid: stationId, name: stationId, url: streamUrl),
      clearIcy: true,
    );
    _paused = _focusInterrupted;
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
    if (_paused) return false;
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
    final stopping = _focusPause ?? _stopping;
    if (stopping != null) {
      await _untilCancelled(
        stopping,
        _intentCancelled.future,
      ).timeout(startTimeout);
    }
  }

  Future<bool> _tryCandidates(
    int intent, {
    required bool reportFailure,
    bool reconnect = false,
  }) async {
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
          _playingFor = Stopwatch()..start();
          _publish(RadioPlaybackPhase.playing);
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
            _publish(RadioPlaybackPhase.failed, clearIcy: true);
            if (reportFailure) return false;
            throw StateError('Audio player is still stopping');
          }
        } finally {
          if (identical(_startupError, startError)) _startupError = null;
        }
      }
      if (_isCurrent(intent)) {
        if (reconnect && _scheduleRetry(intent)) return false;
        _publish(RadioPlaybackPhase.failed, clearIcy: true);
        if (!reportFailure) throw StateError('All stream candidates failed');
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
    _retryTimer?.cancel();
    _retryTimer = null;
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
    if (_disposed || _paused || _focusInterrupted) return;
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
    if ((_playingFor?.elapsed ?? Duration.zero) >=
        const Duration(seconds: 30)) {
      _retryIndex = 0;
    }
    unawaited(_tryCandidates(intent, reportFailure: true, reconnect: true));
  }

  bool _scheduleRetry(int intent) {
    if (_paused || _focusInterrupted || _retryIndex >= retryDelays.length) {
      return false;
    }
    _publish(RadioPlaybackPhase.buffering, clearIcy: true);
    _retryTimer = Timer(retryDelays[_retryIndex++], () {
      _retryTimer = null;
      _candidateIndex = 0;
      unawaited(_reloadSelected(intent, reconnect: true));
    });
    return true;
  }

  Future<void> _reloadSelected(int intent, {required bool reconnect}) async {
    try {
      await _preparePlayer();
      if (_isCurrent(intent) && !_paused) {
        await _tryCandidates(intent, reportFailure: true, reconnect: reconnect);
      }
    } catch (error) {
      if (!_isCurrent(intent) || _paused) return;
      _publish(RadioPlaybackPhase.failed, clearIcy: true);
      if (!reconnect) rethrow;
      developer.log(
        'Radio reconnect failed',
        name: 'radio.playback',
        error: error.runtimeType,
      );
    }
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
  }

  Future<void> pauseStation(String stationId) {
    if (_selectedStationId != stationId || _disposed) return Future.value();
    _interruptedStationId = null;
    return _pause();
  }

  Future<void> _pause() async {
    final command = ++_transportCommand;
    _paused = true;
    final waitingToRetry = _retryTimer != null;
    if (waitingToRetry) _newIntent();
    _bufferTimer?.cancel();
    _bufferTimer = null;

    var intent = _intent;
    if (waitingToRetry) _candidateIndex = 0;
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
    final command = ++_transportCommand;
    final intent = _intent;
    if (_focusInterrupted) {
      final request = requestAudioFocus;
      if (request == null || !await request()) return;
      if (!_isCurrent(intent) || command != _transportCommand) return;
      _focusInterrupted = false;
    }
    _interruptedStationId = null;
    _paused = false;
    _retryIndex = 0;
    if (!_started) {
      if (_candidateIndex >= _candidates.length) _candidateIndex = 0;
      _publish(RadioPlaybackPhase.loading);
      await _reloadSelected(intent, reconnect: false);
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
    if (_disposed) return;
    if (_focusInterrupted) {
      if (!canResume) _interruptedStationId = null;
      return;
    }
    _focusInterrupted = true;
    final stationId = _selectedStationId;
    if (stationId == null ||
        _paused ||
        _playback.phase == RadioPlaybackPhase.failed) {
      return;
    }
    _interruptedStationId = canResume ? stationId : null;
    final pause = _pause();
    _started = false;
    _candidateIndex = 0;
    _focusPause = pause;
    try {
      await pause;
    } finally {
      if (identical(_focusPause, pause)) _focusPause = null;
    }
  }

  Future<void> endInterruption({required bool canResume}) async {
    if (!_focusInterrupted || _disposed) return;
    final pendingPause = _focusPause;
    if (pendingPause != null) {
      try {
        await pendingPause;
      } catch (_) {
        // A fresh load can recover a source whose native pause failed.
      }
    }
    if (!_focusInterrupted || _disposed) return;
    _focusInterrupted = false;
    final stationId = _interruptedStationId;
    _interruptedStationId = null;
    if (!canResume || stationId == null || stationId != _selectedStationId) {
      return;
    }
    ++_transportCommand;
    _paused = false;
    _candidateIndex = 0;
    _publish(RadioPlaybackPhase.loading, clearIcy: true);
    await _reloadSelected(_intent, reconnect: true);
  }

  Future<void> disconnectOutput() async {
    _interruptedStationId = null;
    final stationId = _selectedStationId;
    if (stationId != null &&
        !_paused &&
        _playback.phase != RadioPlaybackPhase.failed) {
      await _pause();
    }
  }

  bool _isCurrent(int intent) => !_disposed && _intent == intent;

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
    await _playbackController.close();
  }
}
