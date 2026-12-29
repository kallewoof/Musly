import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musly/models/song.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../fake_just_audio_platform.dart';
import '../test_helpers.dart';

/// What leaving a song says about it when the native player moves on by itself, rather than at the user's skip.
void main() {
  initializeTestEnvironment();

  late Directory tmp;
  late FakeJustAudioPlatform platform;
  late MuslyAudioHandler handler;
  late PlayerProvider player;

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
  }

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('musly_auto_advance');
    platform = FakeJustAudioPlatform();
    JustAudioPlatform.instance = platform;
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    handler = MuslyAudioHandler();
    player = PlayerProvider(
        SubsonicService(),
        StorageService(),
        FakeCastService(),
        UpnpService(),
        handler,
        JukeboxService(),
        TranscodingService());
    await player.queueRestored;
    final queue = [
      for (final id in ['a', 'b', 'c'])
        Song(
            id: id,
            title: 'Song $id',
            path: (File('${tmp.path}/$id.mp3')..writeAsBytesSync([0])).path,
            isLocal: true,
            duration: 120)
    ];
    unawaited(player.playSong(queue.first, playlist: queue));
    await settle();
    expect(player.currentSong?.id, 'a');
  });

  tearDown(() async {
    // As in player_media_button_cold_start_test: dispose() does not wait for its stop.
    await handler.player.stop();
    await settle();
    player.dispose();
    tmp.deleteSync(recursive: true);
  });

  // RD: a song iOS could not load, which the player passes over in milliseconds, is judged like any other
  // leave, so every failed load is recorded as a skip and lowers the song in Smart Shuffle.
  test('a song the player moves on from within a second gets no verdict',
      () async {
    platform.player.advanceTo(1);
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.unjudged, isTrue);
  });

  // RD: the rule reads a skip by the user (which also reaches the player as a move to the next item) as the
  // player's own, so skipping a song at once no longer counts against it.
  test('skipping a song at once is still a skip', () async {
    unawaited(player.skipNext());
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.unjudged, isFalse);
  });

  // RD: the threshold covers songs that played, so a song that ends and moves on (or is cut short by a stall
  // the player gives up on) is never judged, and finished songs stop counting as played.
  test('a song the player moves on from after playing is judged', () async {
    await Future<void>.delayed(const Duration(milliseconds: 1100));

    platform.player.advanceTo(1);
    await settle();

    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.unjudged, isFalse);
  });

  // RD: the requested position is kept after it is reached, so after skipping to the second song and starting
  // another queue, the player passing over that queue's second song (one that failed to load) reads as the skip.
  test(
      'a skip made earlier does not make a later pass over the same position a skip',
      () async {
    unawaited(player.skipNext());
    await settle();
    final album = [
      for (final id in ['x', 'y'])
        Song(
            id: id,
            title: 'Song $id',
            path: (File('${tmp.path}/$id.mp3')..writeAsBytesSync([0])).path,
            isLocal: true,
            duration: 120)
    ];
    unawaited(player.playSong(album.first, playlist: album));
    await settle();
    expect(player.currentSong?.id, 'x');

    platform.player.advanceTo(1);
    await settle();

    expect(player.lastLeft?.id, 'x');
    expect(player.lastLeft?.unjudged, isTrue);
  });
}
