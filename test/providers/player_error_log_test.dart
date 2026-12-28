import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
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
import '../fake_just_audio_platform.dart';
import '../test_helpers.dart';

/// What the playback log keeps of the native player's errors.
void main() {
  initializeTestEnvironment();

  late Directory tmp;
  late FakeJustAudioPlatform platform;
  late MuslyAudioHandler handler;
  late PlayerProvider player;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('musly_error_log');
    platform = FakeJustAudioPlatform();
    JustAudioPlatform.instance = platform;
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    PlaybackLog.instance.file = () async => File('${tmp.path}/log.txt');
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
  });

  tearDown(() async {
    // As in player_media_button_cold_start_test: dispose() does not wait for its stop.
    await handler.player.stop();
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
    player.dispose();
    tmp.deleteSync(recursive: true);
  });

  Song local(String id) {
    final path = '${tmp.path}/$id.mp3';
    File(path).writeAsBytesSync([0]);
    return Song(
        id: id, title: 'Song $id', path: path, isLocal: true, duration: 120);
  }

  // RD: the player's errors are left to the state stream's handler, which never sees one (just_audio drops them
  // there), so when iOS moves past a song it could not load, the playback log says nothing of why.
  test('a song the native player could not load is logged with its error',
      () async {
    final queue = [local('a'), local('b')];
    unawaited(player.playSong(queue.first, playlist: queue));
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }

    platform.player.failItem(PlatformException(
        code: '-11800',
        message: 'The operation could not be completed',
        details: {'index': 1}));
    await pumpEventQueue();
    await PlaybackLog.instance.record('-');

    expect(
        File('${tmp.path}/log.txt').readAsLinesSync(),
        contains(endsWith(
            'player error: -11800 The operation could not be completed {index: 1}')));
  });
}
