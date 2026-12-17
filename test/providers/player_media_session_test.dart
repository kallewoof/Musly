import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/song.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/playback_log.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

/// What the player shows the system's media session before anything plays, and what it logs of its commands.
void main() {
  initializeTestEnvironment();

  late MuslyAudioHandler handler;
  late PlayerProvider player;
  late Directory logDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    logDir = Directory.systemTemp.createTempSync('musly_playback_log_');
    PlaybackLog.instance.file =
        () async => File('${logDir.path}/playback_log.txt');
    handler = MuslyAudioHandler();
    player = PlayerProvider(SubsonicService(), StorageService(),
        FakeCastService(), UpnpService(), handler, JukeboxService(), TranscodingService());
    await player.queueRestored;
  });

  tearDown(() {
    player.dispose();
    logDir.deleteSync(recursive: true);
  });

  /// The player on song `a`, paused, with the media session as a fresh start leaves it: no song, idle.
  Future<void> pausedOnASong() async {
    player.queue.add(Song(id: 'a', title: 'A', duration: 200));
    await player.adoptTrackAt(0);
    handler
      ..clearNowPlaying()
      ..republishPlaybackState();
    expect(handler.playbackState.value.processingState,
        AudioProcessingState.idle);
  }

  // RD: the song is handed to the media session but the state is not published again (it depends on the song,
  // and no player event follows), so the session still says idle: iOS shows nothing for Musly and sends the
  // headphone press to another app.
  test('shows the current song as paused, ready to play', () async {
    await pausedOnASong();

    expect(player.showPausedInMediaSession(), isTrue);

    expect(handler.mediaItem.value?.id, 'a');
    expect(handler.playbackState.value.processingState,
        AudioProcessingState.ready);
    expect(handler.playbackState.value.playing, isFalse);
  });

  // RD: the session is claimed while the player is playing or has no song, so silence is played over the
  // user's music, or another app is stopped for a press that then starts nothing.
  test('has nothing to show with no song, or while playing', () async {
    expect(player.showPausedInMediaSession(), isFalse);

    await pausedOnASong();
    player.debugSetPlaying(true);

    expect(player.showPausedInMediaSession(), isFalse);
    expect(handler.mediaItem.value?.id, isNot('a'));
  });

  // RD: the screen's own commands are not logged, or are logged as the system's, so the log cannot show whether
  // a pause came from a tap in Musly or from the headphones.
  test("logs the screen's commands without marking them as the system's",
      () async {
    await pausedOnASong();

    await player.pause();
    await PlaybackLog.instance.record('-');

    final log = [
      for (final l in File('${logDir.path}/playback_log.txt').readAsLinesSync())
        l.substring(l.indexOf('] ') + 2)
    ];
    expect(log, contains('pause requested'));
    expect(log.where((l) => l.startsWith('system:')), isEmpty);
  });
}
