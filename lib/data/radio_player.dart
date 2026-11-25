import 'dart:async';
import 'dart:developer' as developer;

import 'package:just_audio/just_audio.dart';

class PlaybackFailure {
  const PlaybackFailure(this.stationId);
  final String stationId;
}

class AudioPlayerService {
  AudioPlayerService({
    AudioPlayer Function()? playerFactory,
    this.startTimeout = const Duration(seconds: 12),
    this.bufferTimeout = const Duration(seconds: 20),
  }) : _createPlayer = playerFactory ?? AudioPlayer.new;

  final AudioPlayer Function() _createPlayer;
  final Duration startTimeout;
  final Duration bufferTimeout;
  AudioPlayer? _player;
  StreamSubscription<PlayerState>? _stateSubscription;
  StreamSubscription<PlayerException>? _errorSubscription;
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

  Stream<String?> get currentStationStream => _currentStationController.stream;
  Stream<PlaybackFailure> get playbackFailureStream =>
      _failureController.stream;
  String? get currentStationId => _currentStationId;

  Future<void> initialize() async {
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
  }) async {
    final intent = _newIntent();
    _bufferTimer?.cancel();
    _bufferTimer = null;
    _selectedStationId = stationId;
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
    await initialize();
    if (!_isCurrent(intent)) return false;
    final stopping = _stopping;
    if (stopping != null) {
      await _untilCancelled(
        stopping,
        _intentCancelled.future,
      ).timeout(startTimeout);
      if (!_isCurrent(intent)) return false;
    }
    return _tryCandidates(intent, reportFailure: false);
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
        _bufferTimer?.cancel();
        _bufferTimer = null;
        _started = false;
        try {
          await _untilCancelled(
            player.setUrl(url),
            cancelled,
          ).timeout(startTimeout);
          if (!_isCurrent(intent) || attempt != _attempt) return false;
          if (_paused) return false;
          if (startError.isCompleted) throw StateError('Stream failed');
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
          if (!_isCurrent(intent) || attempt != _attempt) return false;
          _started = true;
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

  void _onState(PlayerState state) {
    if (!_started || _paused || _switchingIntent != null || _disposed) return;
    // Some backends report playing=false while buffering without a user pause.
    if (state.processingState == ProcessingState.buffering) {
      final intent = _intent;
      final attempt = _attempt;
      _bufferTimer ??= Timer(bufferTimeout, () {
        _bufferTimer = null;
        if (_isCurrent(intent) && attempt == _attempt && !_paused) _onError();
      });
    } else {
      _bufferTimer?.cancel();
      _bufferTimer = null;
      if (state.processingState == ProcessingState.completed) _onError();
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
    unawaited(_tryCandidates(intent, reportFailure: true));
  }

  Future<void> stop() async {
    _newIntent();
    ++_attempt;
    _bufferTimer?.cancel();
    _bufferTimer = null;
    _started = false;
    _selectedStationId = null;
    _setCurrentStation(null);
    await _stopPlayer();
  }

  Future<void> pauseStation(String stationId) async {
    if (_selectedStationId != stationId || _disposed) return;
    _paused = true;
    _bufferTimer?.cancel();
    _bufferTimer = null;
    await _player?.pause();
  }

  Future<void> resumeStation(String stationId) async {
    if (_selectedStationId != stationId || _disposed) return;
    _paused = false;
    if (!_started && _switchingIntent == null && _candidateIndex > 0) {
      _candidateIndex--;
      await _tryCandidates(_intent, reportFailure: true);
      return;
    }
    final player = _player;
    if (player == null) throw StateError('Audio player is unavailable');
    unawaited(player.play().catchError((Object _) => _onError()));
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
    await _player?.dispose();
    await _currentStationController.close();
    await _failureController.close();
  }
}
