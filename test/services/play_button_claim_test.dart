import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/song.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/play_button_claim.dart';
import 'package:musly/services/playback_log.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

/// A player with a saved queue still to come back, then [song] paused; [canShow] false stands for nothing of
/// its own to play (no song, playing already, another device renders).
class _Player extends PlayerProvider {
  _Player()
      : super(SubsonicService(), StorageService(), FakeCastService(),
            UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());

  final restored = Completer<void>();
  Song? song = Song(id: 'a', title: 'A');
  bool playing = false;
  bool canShow = true;
  final shown = <String?>[];

  @override
  Future<void> get queueRestored => restored.future;
  @override
  Song? get currentSong => song;
  @override
  bool get isPlaying => playing;

  @override
  bool showPausedInMediaSession() {
    if (!canShow) return false;
    shown.add(song?.id);
    return true;
  }

  void change(void Function() to) {
    to();
    notifyListeners();
  }
}

void main() {
  initializeTestEnvironment();

  const channel = MethodChannel('test/now_playing_claim');
  late _Player player;
  late Directory logDir;
  late int claims;
  Object? nativeError;
  PlayButtonClaim? claim;

  /// Starts the claim service for [player], stopped again after the test.
  PlayButtonClaim started() =>
      claim = PlayButtonClaim(player, channel: channel)..start();

  Future<List<String>> logged() async {
    await PlaybackLog.instance.record('-');
    return (await File('${logDir.path}/playback_log.txt').readAsLines())
        .map((l) => l.substring(l.indexOf('] ') + 2))
        .where((l) => l != '-')
        .toList();
  }

  void lifecycle(AppLifecycleState state) =>
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(state);

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUp(() {
    player = _Player();
    claims = 0;
    nativeError = null;
    logDir = Directory.systemTemp.createTempSync('musly_playback_log_');
    PlaybackLog.instance.file =
        () async => File('${logDir.path}/playback_log.txt');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'claim');
      claims++;
      if (nativeError case final e?) throw e;
      return null;
    });
  });

  tearDown(() {
    claim?.stop();
    lifecycle(AppLifecycleState.resumed);
    player.dispose();
    logDir.deleteSync(recursive: true);
  });

  // RD: the claim is made before the saved queue is back, with no song to show, and never again; or it waits
  // for a change of lifecycle that a start in the foreground never sends. Either way a fresh open leaves the
  // headphone button with the other app.
  test('a start in the foreground claims once the saved queue is back',
      () async {
    lifecycle(AppLifecycleState.resumed);
    started();
    await settle();
    expect(claims, 0);

    player.restored.complete();
    await settle();

    expect(player.shown, ['a']);
    expect(claims, 1);
    expect(await logged(), contains('play button claimed'));
  });

  // RD: a start in the background claims too. iOS starts the app that way to hand it a headphone press, and
  // the silence would then play over the song the press starts.
  test('a start in the background does not claim', () async {
    lifecycle(AppLifecycleState.paused);
    started();

    player.restored.complete();
    await settle();

    expect(claims, 0);
  });

  // RD: the claim is made only at the start, so after another app has played, coming back to Musly leaves the
  // button with that app.
  test('coming to the front claims', () async {
    lifecycle(AppLifecycleState.paused);
    started();
    player.restored.complete();
    await settle();

    lifecycle(AppLifecycleState.resumed);
    await settle();

    expect(claims, 1);
  });

  // RD: the silence is played whatever the player is doing: over its own playing song, or with no song, when a
  // press then starts nothing and the other app has been stopped for it.
  test('does not claim when the player has nothing of its own to start',
      () async {
    player.canShow = false;
    lifecycle(AppLifecycleState.resumed);
    started();
    player.restored.complete();
    await settle();

    expect(claims, 0);
  });

  // RD: a claim the system refuses (a phone call holds the audio) throws out of the lifecycle callback, or is
  // dropped without a trace, so a press that went to the other app cannot be explained.
  test('a refused claim is logged, not thrown', () async {
    nativeError = PlatformException(code: 'CLAIM_FAILED', message: 'busy');
    lifecycle(AppLifecycleState.resumed);
    started();
    player.restored.complete();

    await claim!.claim();

    expect(await logged(),
        contains(startsWith('play button not claimed: PlatformException')));
  });

  // RD: the media session keeps showing the song from the claim after another device's queue is taken over,
  // so the lock screen names a song the press will not start; or it is shown again on every position tick.
  test('shows the song a press would start when that changes while paused',
      () async {
    lifecycle(AppLifecycleState.resumed);
    started();
    player.restored.complete();
    await settle();

    player.change(() {});
    player.change(() => player.song = Song(id: 'b', title: 'B'));
    player.change(() {
      player.playing = true;
      player.song = Song(id: 'c', title: 'C');
    });

    expect(player.shown, ['a', 'b']);
    expect(claims, 1);
  });
}
