import 'dart:async';
import 'dart:developer' as developer;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';

import 'models/radio_station.dart';
import 'radio_player.dart';

class RadioAudioHandler extends BaseAudioHandler {
  RadioAudioHandler(this._player) {
    _update(_player.playback);
    _player.playbackStream.listen(_update, onDone: _detachSession);
  }

  final AudioPlayerService _player;
  RadioStation? _station;
  RadioPlaybackPhase? _phase;
  StreamSubscription<AudioInterruptionEvent>? _interruptions;
  StreamSubscription<void>? _unplugged;

  static Future<void> configurePlatform(AudioPlayerService player) async {
    if (kIsWeb) return;
    final platform = defaultTargetPlatform;
    final mobile =
        platform == TargetPlatform.android || platform == TargetPlatform.iOS;
    if (!mobile && platform != TargetPlatform.windows) return;

    final session = mobile ? await AudioSession.instance : null;
    await session?.configure(const AudioSessionConfiguration.music());

    RadioAudioHandler handler;
    try {
      handler = await AudioService.init(
        builder: () => RadioAudioHandler(player),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.example.radio_app.playback',
          androidNotificationChannelName: 'Радио',
          androidResumeOnClick: false,
          androidStopForegroundOnPause: false,
        ),
      );
    } catch (error) {
      if (mobile) rethrow;
      developer.log(
        'Windows media controls unavailable',
        name: 'radio.playback',
        error: error.runtimeType,
      );
      return;
    }
    if (session != null) handler._attachSession(session);
  }

  static Future<bool> requestAudioFocus() async =>
      (await AudioSession.instance).setActive(true);

  void _attachSession(AudioSession session) {
    _interruptions = session.interruptionEventStream.listen((event) {
      if (event.type == AudioInterruptionType.duck) return;
      _handleSessionCommand(
        event.begin
            ? _player.interrupt(canResume: true)
            : _player.endInterruption(
                canResume: event.type == AudioInterruptionType.pause,
              ),
      );
    });
    _unplugged = session.becomingNoisyEventStream.listen(
      (_) => _handleSessionCommand(_player.disconnectOutput()),
    );
  }

  void _handleSessionCommand(Future<void> command) {
    unawaited(
      command.catchError((Object error) {
        developer.log(
          'Audio session command failed',
          name: 'radio.playback',
          error: error.runtimeType,
        );
      }),
    );
  }

  void _detachSession() {
    unawaited(_interruptions?.cancel());
    unawaited(_unplugged?.cancel());
  }

  void _update(RadioPlayback state) {
    final inactive = state.phase == RadioPlaybackPhase.idle;
    final station = inactive ? null : state.station;
    if (_station != station) {
      _station = station;
      mediaItem.add(station == null ? null : _mediaItem(station));
    }
    if (state.phase == _phase) return;
    _phase = state.phase;

    final playing =
        state.phase == RadioPlaybackPhase.playing ||
        state.phase == RadioPlaybackPhase.buffering;
    final processingState = switch (state.phase) {
      RadioPlaybackPhase.idle => AudioProcessingState.idle,
      RadioPlaybackPhase.failed => AudioProcessingState.error,
      RadioPlaybackPhase.loading => AudioProcessingState.loading,
      RadioPlaybackPhase.buffering => AudioProcessingState.buffering,
      RadioPlaybackPhase.playing ||
      RadioPlaybackPhase.paused => AudioProcessingState.ready,
    };
    playbackState.add(
      PlaybackState(
        processingState: processingState,
        playing: playing,
        controls: [
          if (!inactive) ...[
            if (playing || state.phase == RadioPlaybackPhase.loading)
              MediaControl.pause
            else
              MediaControl.play,
            MediaControl.stop,
          ],
        ],
        androidCompactActionIndices: inactive ? const [] : const [0, 1],
      ),
    );
  }

  MediaItem _mediaItem(RadioStation station) {
    final uri = Uri.tryParse(station.favicon.trim());
    final hasArtwork =
        uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
    return MediaItem(
      id: station.stationuuid,
      title: station.name,
      artUri: hasArtwork ? uri : null,
      isLive: true,
    );
  }

  @override
  Future<void> play() async {
    final state = _player.playback;
    final station = state.station;
    if (station != null &&
        (state.phase == RadioPlaybackPhase.paused ||
            state.phase == RadioPlaybackPhase.failed)) {
      await _player.resumeStation(station.stationuuid);
    }
  }

  @override
  Future<void> pause() async {
    final state = _player.playback;
    final station = state.station;
    if (station != null && state.phase != RadioPlaybackPhase.failed) {
      await _player.pauseStation(station.stationuuid);
    }
  }

  @override
  Future<void> stop() => _player.stop();
}
