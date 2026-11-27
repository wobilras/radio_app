import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:radio_app/data/radio_player.dart';

class FakeAudioPlayer extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast(sync: true);
  final errors = StreamController<PlayerException>.broadcast(sync: true);
  final loaded = <String>[];
  final failing = <String>{};
  Completer<void>? loadGate;
  Completer<void>? stopGate;
  final loadStarted = Completer<void>();
  final stopStarted = Completer<void>();
  PlayerState state = PlayerState(false, ProcessingState.idle);
  bool disposed = false;

  final icy = StreamController<IcyMetadata?>.broadcast(sync: true);
  UriAudioSource? _source;
  PlaybackEvent _event = PlaybackEvent();

  @override
  PlaybackEvent get playbackEvent => _event;

  @override
  SequenceState get sequenceState => SequenceState(
    sequence: [if (_source case final source?) source],
    currentIndex: 0,
    shuffleIndices: const [0],
    shuffleModeEnabled: false,
    loopMode: LoopMode.off,
  );

  void emitIcy(String title, {DateTime? date}) {
    final metadata = IcyMetadata(
      info: IcyInfo(title: title, url: null),
      headers: null,
    );
    _event = PlaybackEvent(updateTime: date, icyMetadata: metadata);
    icy.add(metadata);
  }

  @override
  Stream<PlayerState> get playerStateStream async* {
    yield state;
    yield* states.stream;
  }

  @override
  Stream<PlayerException> get errorStream => errors.stream;

  @override
  Stream<IcyMetadata?> get icyMetadataStream => icy.stream;

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    loaded.add(url);
    _source = AudioSource.uri(Uri.parse(url), tag: tag);
    if (!loadStarted.isCompleted) loadStarted.complete();
    final gate = loadGate;
    loadGate = null;
    if (gate != null) await gate.future;
    if (failing.contains(url)) throw StateError('failed');
    state = PlayerState(false, ProcessingState.ready);
    states.add(state);
    return null;
  }

  @override
  Future<void> play() async {
    state = PlayerState(true, ProcessingState.ready);
    states.add(state);
  }

  @override
  Future<void> pause() async {
    state = PlayerState(false, ProcessingState.ready);
    states.add(state);
  }

  @override
  Future<void> stop() async {
    if (!stopStarted.isCompleted) stopStarted.complete();
    final gate = stopGate;
    stopGate = null;
    if (gate != null) await gate.future;
    state = PlayerState(false, ProcessingState.idle);
    states.add(state);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await states.close();
    await errors.close();
    await icy.close();
  }
}

void main() {
  test(
    'a station selected during a temporary interruption waits for focus',
    () async {
      final player = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => player);
      addTearDown(service.dispose);
      await service.playStation('a', 'https://example.test/a');
      await service.interrupt(canResume: true);

      await service.playStation('b', 'https://example.test/b');
      expect(service.playback.station?.stationuuid, 'b');
      expect(service.playback.phase, RadioPlaybackPhase.paused);
      expect(player.loaded, ['https://example.test/a']);

      await service.endInterruption(canResume: true);
      expect(service.playback.phase, RadioPlaybackPhase.playing);
      expect(player.loaded, [
        'https://example.test/a',
        'https://example.test/b',
      ]);
    },
  );

  test(
    'returning from interrupted playback opens the live stream again',
    () async {
      final player = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => player);
      addTearDown(service.dispose);
      const url = 'https://example.test/a';
      await service.playStation('a', url);
      await service.interrupt(canResume: true);
      await service.endInterruption(canResume: true);
      expect(player.loaded, [url, url]);
      expect(service.playback.phase, RadioPlaybackPhase.playing);
    },
  );

  test(
    'manual Play after a missing focus event requires granted focus',
    () async {
      final player = FakeAudioPlayer();
      var granted = false;
      final service = AudioPlayerService(
        playerFactory: () => player,
        requestAudioFocus: () async => granted,
      );
      addTearDown(service.dispose);
      const url = 'https://example.test/a';
      await service.playStation('a', url);
      await service.interrupt(canResume: true);
      await service.resumeStation('a');
      expect(service.playback.phase, RadioPlaybackPhase.paused);
      expect(player.loaded, [url]);
      granted = true;
      await service.resumeStation('a');
      expect(service.playback.phase, RadioPlaybackPhase.playing);
      expect(player.loaded, [url, url]);
    },
  );

  test('system interruption cancels retries until focus returns', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(
      playerFactory: () => player,
      retryDelays: const [Duration(milliseconds: 50)],
    );
    addTearDown(service.dispose);
    const url = 'https://example.test/a';
    await service.playStation('a', url);
    player.errors.add(PlayerException(2001, 'connection lost', null));
    await service.interrupt(canResume: true);
    await Future<void>.delayed(const Duration(milliseconds: 75));
    expect(player.loaded, [url]);
    expect(service.playback.phase, RadioPlaybackPhase.paused);
    await service.endInterruption(canResume: true);
    expect(player.loaded, [url, url]);
    expect(service.playback.phase, RadioPlaybackPhase.playing);

    player.errors.add(PlayerException(2001, 'connection lost', null));
    await service.stop();
    await Future<void>.delayed(const Duration(milliseconds: 75));
    expect(player.loaded, [url, url]);
    expect(service.playback.phase, RadioPlaybackPhase.idle);
  });

  test('reconnection ends after the configured attempts', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(
      playerFactory: () => player,
      retryDelays: const [
        Duration(milliseconds: 5),
        Duration(milliseconds: 10),
      ],
    );
    addTearDown(service.dispose);
    const url = 'https://example.test/a';
    await service.playStation('a', url);
    player.failing.add(url);
    final failed = service.playbackStream.firstWhere(
      (state) => state.phase == RadioPlaybackPhase.failed,
    );
    player.errors.add(PlayerException(2001, 'connection lost', null));
    await failed;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(player.loaded, [url, url, url]);
  });

  test('an established stream recovers after its last source drops', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(
      playerFactory: () => player,
      retryDelays: const [Duration(milliseconds: 10)],
    );
    addTearDown(service.dispose);
    const url = 'https://example.test/a';
    await service.playStation('a', url);
    final recovered = service.playbackStream.firstWhere(
      (state) => state.phase == RadioPlaybackPhase.playing,
    );
    player.errors.add(PlayerException(2001, 'connection lost', null));
    expect(service.playback.phase, RadioPlaybackPhase.buffering);
    expect(player.loaded, [url]);
    await recovered;
    expect(player.loaded, [url, url]);
  });

  test(
    'ICY is retained on pause and cleared for a replacement source',
    () async {
      final player = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => player);
      addTearDown(service.dispose);
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      );

      final titles = <String?>[];
      final states = service.playbackStream.listen(
        (state) => titles.add(state.icyTitle),
      );
      addTearDown(states.cancel);
      player.emitIcy('  Artist - Track  ');
      player.emitIcy('Artist - Track');
      player.emitIcy('    ');
      await Future<void>.delayed(Duration.zero);
      expect(titles, ['Artist - Track']);

      await service.pauseStation('a');
      expect(service.playback.icyTitle, 'Artist - Track');
      await service.resumeStation('a');

      final recovered = service.playbackStream.firstWhere(
        (state) =>
            state.phase == RadioPlaybackPhase.playing && state.icyTitle == null,
      );
      player.errors.add(PlayerException(1, 'failed', null));
      await recovered;
      expect(player.loaded.last, 'https://example.test/second');
      player.emitIcy(
        'Obsolete track',
        date: DateTime.now().subtract(const Duration(seconds: 5)),
      );
      expect(service.playback.icyTitle, isNull);
      player.emitIcy('New track');
      expect(service.playback.icyTitle, 'New track');

      await service.playStation('b', 'https://example.test/other');
      expect(service.playback.icyTitle, isNull);
      await service.stop();
      player.emitIcy('Late track');
      expect(service.playback.station, isNull);
      expect(service.playback.icyTitle, isNull);
    },
  );

  test('an explicit pause cancels automatic interruption recovery', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => player);
    addTearDown(service.dispose);
    await service.playStation('a', 'https://example.test/first');

    await service.interrupt(canResume: true);
    expect(service.playback.phase, RadioPlaybackPhase.paused);
    await service.endInterruption(canResume: true);
    await Future<void>.delayed(Duration.zero);
    expect(service.playback.phase, RadioPlaybackPhase.playing);

    await service.interrupt(canResume: true);
    await service.pauseStation('a');
    await service.endInterruption(canResume: true);
    expect(player.state.playing, isFalse);
    expect(service.playback.phase, RadioPlaybackPhase.paused);
  });

  test(
    'pause during startup cancels the attempt and resume reloads it',
    () async {
      const url = 'https://example.test/live';
      final gate = Completer<void>();
      final player = FakeAudioPlayer()..loadGate = gate;
      final service = AudioPlayerService(playerFactory: () => player);
      addTearDown(service.dispose);
      final firstPlay = service.playStation('a', url);
      await player.loadStarted.future;
      await service.pauseStation('a');

      expect(await firstPlay, isFalse);
      expect(service.playback.phase, RadioPlaybackPhase.paused);
      gate.complete();
      await service.resumeStation('a');
      expect(player.loaded, [url, url]);
      expect(service.playback.phase, RadioPlaybackPhase.playing);
    },
  );

  test('concurrent playback and initialization share a setup retry', () async {
    final player = FakeAudioPlayer();
    final retryGate = Completer<void>();
    var setupAttempts = 0;
    var playersCreated = 0;
    final service = AudioPlayerService(
      playerFactory: () {
        playersCreated++;
        return player;
      },
      configurePlatform: (_) async {
        if (++setupAttempts == 1) throw StateError('setup failed');
        await retryGate.future;
      },
    );
    addTearDown(service.dispose);

    await expectLater(
      service.playStation('a', 'https://example.test/live'),
      throwsStateError,
    );
    expect(service.playback.phase, RadioPlaybackPhase.failed);
    expect(service.playback.station?.stationuuid, 'a');
    expect(playersCreated, 0);

    final initialization = service.initialize();
    final retry = service.playStation('a', 'https://example.test/live');
    retryGate.complete();

    await Future.wait([initialization, retry]);
    expect(await retry, isTrue);
    expect(setupAttempts, 2);
    expect(playersCreated, 1);
    expect(service.playback.phase, RadioPlaybackPhase.playing);
  });

  test('falls back to the next source and retains a single player', () async {
    final player = FakeAudioPlayer()..failing.add('https://example.test/first');
    final service = AudioPlayerService(playerFactory: () => player);
    expect(
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      ),
      isTrue,
    );
    expect(player.loaded, [
      'https://example.test/first',
      'https://example.test/second',
    ]);
    expect(service.playback.station?.stationuuid, 'a');
    await service.pauseStation('a');
    expect(player.state.playing, isFalse);
    await service.resumeStation('a');
    expect(player.state.playing, isTrue);
    await service.dispose();
    expect(player.disposed, isTrue);
  });

  test('reports an error once all candidates fail', () async {
    final player = FakeAudioPlayer()
      ..failing.addAll([
        'https://example.test/first',
        'https://example.test/second',
      ]);
    final service = AudioPlayerService(playerFactory: () => player);
    await expectLater(
      service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      ),
      throwsStateError,
    );
    expect(player.loaded, hasLength(2));
    await service.dispose();
  });

  test(
    'stop supersedes a pending source without publishing a station',
    () async {
      final gate = Completer<void>();
      final player = FakeAudioPlayer()..loadGate = gate;
      final service = AudioPlayerService(playerFactory: () => player);
      final play = service.playStation('a', 'https://example.test/a');
      await player.loadStarted.future;
      await service.stop();
      expect(await play, isFalse);
      expect(service.playback.station?.stationuuid, isNull);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      await service.dispose();
    },
  );

  test('failed stop keeps playback visible until a successful retry', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => player);
    addTearDown(service.dispose);
    await service.playStation('a', 'https://example.test/a');
    player.emitIcy('Artist - Track');
    final before = service.playback;

    final gate = Completer<void>();
    player.stopGate = gate;
    final stopping = service.stop();
    final failure = expectLater(stopping, throwsStateError);
    gate.completeError(StateError('stop failed'));
    await failure;

    expect(service.playback, before);
    expect(service.playback.station?.stationuuid, 'a');
    expect(player.state.playing, isTrue);

    await service.stop();

    expect(player.state.playing, isFalse);
    expect(service.playback.station?.stationuuid, isNull);
    expect(service.playback, (
      station: null,
      phase: RadioPlaybackPhase.idle,
      icyTitle: null,
    ));
  });

  test('an earlier stop does not clear a newly selected station', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => player);
    addTearDown(service.dispose);
    await service.playStation('a', 'https://example.test/a');

    final gate = Completer<void>();
    player.stopGate = gate;
    final stopping = service.stop();
    final whileStopping = service.playback;
    final next = service.playStation('b', 'https://example.test/b');
    expect(service.playback.station?.stationuuid, 'b');
    gate.complete();

    await stopping;
    expect(service.playback.station?.stationuuid, 'b');
    expect(await next, isTrue);
    expect(whileStopping.station?.stationuuid, 'a');
    expect(service.playback.station?.stationuuid, 'b');
  });

  test(
    'new station starts while the previous source is still loading',
    () async {
      final gate = Completer<void>();
      final player = FakeAudioPlayer()..loadGate = gate;
      final service = AudioPlayerService(playerFactory: () => player);
      final first = service.playStation('a', 'https://example.test/a');
      await player.loadStarted.future;
      expect(await service.playStation('b', 'https://example.test/b'), isTrue);
      gate.complete();
      expect(await first, isFalse);
      expect(service.playback.station?.stationuuid, 'b');
      await service.dispose();
    },
  );

  test('new station waits for an earlier stop to finish', () async {
    final gate = Completer<void>();
    final player = FakeAudioPlayer()
      ..failing.add('https://example.test/a')
      ..stopGate = gate;
    final service = AudioPlayerService(playerFactory: () => player);
    final first = service.playStation('a', 'https://example.test/a');
    await player.stopStarted.future;
    final second = service.playStation('b', 'https://example.test/b');
    await Future<void>.delayed(Duration.zero);
    expect(player.loaded, ['https://example.test/a']);
    gate.complete();
    expect(await first, isFalse);
    expect(await second, isTrue);
    expect(player.state.playing, isTrue);
    await service.dispose();
  });

  test(
    'late error advances to the next source and emits one final failure',
    () async {
      final player = FakeAudioPlayer()
        ..failing.add('https://example.test/second');
      final service = AudioPlayerService(
        playerFactory: () => player,
        retryDelays: const [],
      );
      final failed = service.playbackStream.firstWhere(
        (state) => state.phase == RadioPlaybackPhase.failed,
      );
      final events = <RadioPlaybackPhase>[];
      final subscription = service.playbackStream.listen(
        (state) => events.add(state.phase),
      );
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      );
      player.errors.add(PlayerException(1, 'failed', null));
      expect((await failed).station?.stationuuid, 'a');
      expect(player.loaded, [
        'https://example.test/first',
        'https://example.test/second',
      ]);
      player.failing.clear();
      await service.playStation('a', 'https://example.test/first');
      await Future<void>.delayed(Duration.zero);
      expect(
        events.where((phase) => phase == RadioPlaybackPhase.failed),
        hasLength(1),
      );
      expect(events.last, RadioPlaybackPhase.playing);
      await subscription.cancel();
      await service.dispose();
    },
  );

  test(
    'short buffering does not switch streams, prolonged buffering does',
    () async {
      final player = FakeAudioPlayer();
      final service = AudioPlayerService(
        playerFactory: () => player,
        bufferTimeout: const Duration(milliseconds: 40),
      );
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      );
      player.states.add(PlayerState(false, ProcessingState.buffering));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      player.states.add(PlayerState(true, ProcessingState.ready));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.loaded, ['https://example.test/first']);
      player.states.add(PlayerState(false, ProcessingState.buffering));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(player.loaded, [
        'https://example.test/first',
        'https://example.test/second',
      ]);
      await service.dispose();
    },
  );

  test('a stalled source times out and tries the next candidate', () async {
    final gate = Completer<void>();
    final player = FakeAudioPlayer()..loadGate = gate;
    final service = AudioPlayerService(
      playerFactory: () => player,
      startTimeout: const Duration(milliseconds: 30),
    );
    expect(
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      ),
      isTrue,
    );
    expect(player.loaded, [
      'https://example.test/first',
      'https://example.test/second',
    ]);
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    await service.dispose();
  });

  test(
    'an error during source loading advances to the next candidate',
    () async {
      final gate = Completer<void>();
      final player = FakeAudioPlayer()..loadGate = gate;
      final service = AudioPlayerService(playerFactory: () => player);
      final play = service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      );
      await player.loadStarted.future;
      player.errors.add(PlayerException(1, 'failed', null));
      gate.complete();
      expect(await play, isTrue);
      expect(player.loaded, [
        'https://example.test/first',
        'https://example.test/second',
      ]);
      await service.dispose();
    },
  );

  test(
    'late error switches to the next source without losing the station',
    () async {
      final player = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => player);
      await service.playStation(
        'a',
        'https://example.test/first',
        candidates: [
          'https://example.test/first',
          'https://example.test/second',
        ],
      );
      player.errors.add(PlayerException(1, 'failed', null));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.loaded, [
        'https://example.test/first',
        'https://example.test/second',
      ]);
      expect(service.playback.station?.stationuuid, 'a');
      await service.dispose();
    },
  );

  test('an error while paused does not start the next stream', () async {
    final player = FakeAudioPlayer();
    final service = AudioPlayerService(playerFactory: () => player);
    await service.playStation(
      'a',
      'https://example.test/first',
      candidates: ['https://example.test/first', 'https://example.test/second'],
    );
    await service.pauseStation('a');
    player.errors.add(PlayerException(1, 'failed', null));
    await Future<void>.delayed(Duration.zero);
    expect(player.loaded, ['https://example.test/first']);
    await service.dispose();
  });
}
