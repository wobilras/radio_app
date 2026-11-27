import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/radio_audio_handler.dart';
import 'package:radio_app/data/radio_player.dart';

import 'radio_player_test.dart' show FakeAudioPlayer;

void main() {
  test(
    'system Play can retry a failed station and retains its media item',
    () async {
      const url = 'https://example.test/live';
      final native = FakeAudioPlayer()..failing.add(url);
      final service = AudioPlayerService(playerFactory: () => native);
      final handler = RadioAudioHandler(service);
      addTearDown(service.dispose);
      await expectLater(service.playStation('radio', url), throwsStateError);
      await Future<void>.delayed(Duration.zero);
      expect(handler.mediaItem.value?.id, 'radio');
      expect(handler.playbackState.value.controls, contains(MediaControl.play));

      native.failing.clear();
      await handler.play();
      expect(service.playback.phase, RadioPlaybackPhase.playing);
      expect(native.loaded, [url, url]);
    },
  );

  test(
    'system commands control the same live player and publish its state',
    () async {
      final native = FakeAudioPlayer();
      final service = AudioPlayerService(playerFactory: () => native);
      final handler = RadioAudioHandler(service);
      addTearDown(service.dispose);
      final station = RadioStation(
        stationuuid: 'radio',
        name: 'Radio',
        url: 'https://example.test/live',
        favicon: 'https://example.test/logo.png',
      );

      await service.playStation(
        station.stationuuid,
        station.url,
        station: station,
      );
      await Future<void>.delayed(Duration.zero);
      expect(handler.mediaItem.value?.id, station.stationuuid);
      expect(handler.mediaItem.value?.title, station.name);
      expect(handler.mediaItem.value?.artUri, Uri.parse(station.favicon));
      expect(handler.mediaItem.value?.duration, isNull);
      expect(handler.playbackState.value.playing, isTrue);
      expect(handler.playbackState.value.systemActions, isEmpty);

      await handler.pause();
      await Future<void>.delayed(Duration.zero);
      expect(service.playback.phase, RadioPlaybackPhase.paused);
      expect(handler.playbackState.value.playing, isFalse);

      await handler.play();
      await Future<void>.delayed(Duration.zero);
      expect(service.playback.phase, RadioPlaybackPhase.playing);
      expect(native.loaded, [station.url]);

      await handler.stop();
      await Future<void>.delayed(Duration.zero);
      expect(service.playback.station, isNull);
      expect(handler.mediaItem.value, isNull);
      expect(
        handler.playbackState.value.processingState,
        AudioProcessingState.idle,
      );
      await handler.play();
      expect(native.loaded, [station.url]);
    },
  );
}
