import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../fake_queue_server.dart';
import '../test_helpers.dart';

/// What the player does when playback stops making progress: a damaged file that leaves the decoder stuck
/// must not halt the queue.
void main() {
  initializeTestEnvironment();

  late FakeQueueServer server;
  late SubsonicService service;
  late PlayerProvider player;

  Song song(String id) => Song(id: id, title: 'T-$id', duration: 200);

  setUp(() async {
    server = FakeQueueServer();
    await server.start();
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    service = SubsonicService();
    await service.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p'));
    player = PlayerProvider(
      service,
      StorageService(),
      FakeCastService(),
      UpnpService(),
      MuslyAudioHandler(),
      JukeboxService(),
      TranscodingService(),
    );
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(0);
  });

  tearDown(() async {
    player.dispose();
    await server.stop();
  });

  /// Runs [ticks] checks, the way the one-second timer would. Moving on starts loading the next song,
  /// which has no audio backend in tests; the guarded zone absorbs that.
  Future<void> check(int ticks) async {
    runZonedGuarded(() {
      for (var i = 0; i < ticks; i++) {
        player.checkForStallAtEnd();
      }
    }, (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // RD: a damaged file leaves the decoder stuck at the song's end while still playing, so nothing ever moves
  // on and the queue halts there.
  test('a song stuck at its end moves on to the next', () async {
    await player.seek(const Duration(seconds: 199));
    player.debugSetPlaying(true);

    await check(4);

    expect(player.currentSong?.id, 'b');
  });

  // RD: moving on jumps to the next entry of the loaded gapless playlist, which the stuck decoder never
  // starts, so the queue halts on the next song at 0:00 instead. Tests have no decoder to get stuck, so
  // the jump would appear to work here: what is checked is that the stuck playlist is replaced.
  test('a stuck gapless queue loads the next song afresh', () async {
    final stuck = ConcatenatingAudioSource(children: []);
    player.debugGaplessSource = stuck;
    await player.seek(const Duration(seconds: 199));
    player.debugSetPlaying(true);

    await check(4);

    expect(player.currentSong?.id, 'b');
    expect(player.debugGaplessSource, isNot(same(stuck)));
  });

  // RD: the recovery ignores repeat-one and moves to the next song, so a song set to repeat plays once.
  test('with repeat-one a stuck song starts over', () async {
    player.setRepeatMode(RepeatMode.one);
    await player.seek(const Duration(seconds: 199));
    player.debugSetPlaying(true);

    await check(4);

    expect(player.currentSong?.id, 'a');
    expect(player.position, Duration.zero);
  });

  // RD: a stream stalled on mobile data in a song's last seconds is taken for a stuck decoder, so the song stops
  // for seconds and then starts over (on repeat-one) or is cut short, instead of finishing once the data arrives.
  test('a song buffering at its end is left alone', () async {
    player.setRepeatMode(RepeatMode.one);
    await player.seek(const Duration(seconds: 199));
    player.debugSetPlaying(true);
    player.debugBuffering = true;

    await check(10);

    expect(player.currentSong?.id, 'a');
    expect(player.position, const Duration(seconds: 199));
  });

  // RD: the restart of a song stuck at its end is not counted as a loop, so two plays go into one listen (281 s
  // heard of a 139 s song) and the play count falls one short.
  test('with repeat-one a stuck song starting over is a listen of its own',
      () async {
    player.setRepeatMode(RepeatMode.one);
    await player.seek(const Duration(seconds: 199));
    player.debugSetPlaying(true);
    final serial = player.listenSerial;

    await check(4);

    expect(player.listenSerial, serial + 1);
    expect(player.lastLeft?.id, 'a');
  });

  // RD: the watchdog takes any pause in progress for a stuck file, so a song buffering on a slow network is
  // skipped part-way through.
  test('a pause in progress mid-song is left alone', () async {
    await player.seek(const Duration(seconds: 60));
    player.debugSetPlaying(true);

    await check(10);

    expect(player.currentSong?.id, 'a');
  });

  // RD: a song paused in its last seconds counts as stuck, so it is skipped while the user is away.
  test('a song paused near its end is left alone', () async {
    await player.seek(const Duration(seconds: 199));

    await check(10);

    expect(player.currentSong?.id, 'a');
  });

  // RD: the check exists but is never scheduled, so outside tests nothing runs it and a stuck song stays
  // stuck.
  test('the check runs on its own once a second', () async {
    // Built inside a guarded zone: the timer's callback runs in the zone the timer was made in, and
    // moving on starts loading the next song, which has no audio backend in tests.
    late PlayerProvider timed;
    runZonedGuarded(() {
      timed = PlayerProvider(
        service,
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService(),
      );
    }, (_, __) {});
    timed.queue.addAll([song('a'), song('b')]);
    await timed.adoptTrackAt(0);
    await timed.seek(const Duration(seconds: 199));
    timed.debugSetPlaying(true);

    await Future<void>.delayed(const Duration(milliseconds: 4500));

    expect(timed.currentSong?.id, 'b');
    timed.dispose();
  });

  /// Runs [ticks] start checks with the song playing, the way the one-second timer would. A reload stops and
  /// starts the player, which has no audio backend in tests: playing is set again before each check.
  Future<void> checkStart(int ticks) async {
    runZonedGuarded(() {
      for (var i = 0; i < ticks; i++) {
        player.debugSetPlaying(true);
        player.checkForStallAtStart();
      }
    }, (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // RD: a song whose stream failed to open (the server restarting while the next song loads) waits at 0:00
  // for good, the player showing it playing; or it is reloaded at once, before a slow stream had time.
  test('a song that does not start within 8 s is loaded again', () async {
    final stuck = ConcatenatingAudioSource(children: []);
    player.debugGaplessSource = stuck;

    await checkStart(7);
    expect(player.debugGaplessSource, same(stuck));

    await checkStart(1);
    expect(player.currentSong?.id, 'a');
    expect(player.debugGaplessSource, isNot(same(stuck)),
        reason: 'the stuck source is dropped and the song loaded afresh');
  });

  // RD: an unplayable song (its file gone from the library) is reloaded forever and the queue halts on it; or
  // moving past it counts a skip, marking a song the user never heard as disliked.
  test(
      'a song that never starts is passed over after 4 loads, without a verdict',
      () async {
    await checkStart(8 * 4);
    expect(player.currentSong?.id, 'a');

    await checkStart(8);

    expect(player.currentSong?.id, 'b');
    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.unjudged, isTrue);
  });

  // RD: the watchdog takes a paused song, or one past its start, for a stuck one, reloading or skipping a song
  // the user paused or is listening to.
  test('a paused song, or one that has started, is left alone', () async {
    final source = ConcatenatingAudioSource(children: []);
    player.debugGaplessSource = source;
    runZonedGuarded(() {
      for (var i = 0; i < 50; i++) {
        player.checkForStallAtStart();
      }
    }, (_, __) {});
    await player.seek(const Duration(seconds: 30));

    await checkStart(50);

    expect(player.currentSong?.id, 'a');
    expect(player.debugGaplessSource, same(source));
  });

  // RD: the start check exists but the timer only runs the end check, so outside tests a song stuck at 0:00
  // stays stuck.
  test('the start check runs on its own once a second', () async {
    late PlayerProvider timed;
    runZonedGuarded(() {
      timed = PlayerProvider(
        service,
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService(),
      );
    }, (_, __) {});
    timed.queue.addAll([song('a'), song('b')]);
    await timed.adoptTrackAt(0);
    final stuck = ConcatenatingAudioSource(children: []);
    timed.debugGaplessSource = stuck;
    timed.debugSetPlaying(true);

    await Future<void>.delayed(const Duration(milliseconds: 8500));

    expect(timed.debugGaplessSource, isNot(same(stuck)));
    timed.dispose();
  });

  /// Runs [ticks] mid-song checks with the song playing, as the one-second timer would; playing is set again
  /// before each, since a reload stops the player.
  Future<void> checkMid(int ticks) async {
    runZonedGuarded(() {
      for (var i = 0; i < ticks; i++) {
        player.debugSetPlaying(true);
        player.checkForStallMidSong();
      }
    }, (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // RD: a damaged stretch mid-song stops the decoder for good, the player showing the song playing; or a short
  // pause (a slow network buffering) is taken for one and the song jumps ahead.
  test('a song stuck mid-way for 15 s is loaded again just past the spot',
      () async {
    final stuck = ConcatenatingAudioSource(children: []);
    player.debugGaplessSource = stuck;
    await player.seek(const Duration(seconds: 60));

    // The first check notes where the song is; 15 more without progress make 15 s stuck.
    await checkMid(15);
    expect(player.position, const Duration(seconds: 60));
    expect(player.debugGaplessSource, same(stuck));

    await checkMid(1);
    expect(player.currentSong?.id, 'a');
    expect(player.position, const Duration(seconds: 63));
    expect(player.debugGaplessSource, isNot(same(stuck)));
  });

  // RD: a song that keeps stopping is reloaded forever and the queue halts on it; or leaving it counts a skip
  // against a song the user did not choose to leave.
  test('a song that keeps stopping is left after 3 loads, without a verdict',
      () async {
    await player.seek(const Duration(seconds: 60));

    await checkMid(1 + 15 * 3);
    expect(player.currentSong?.id, 'a');
    expect(player.position, const Duration(seconds: 69));

    await checkMid(15);
    expect(player.currentSong?.id, 'b');
    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.unjudged, isTrue);
  });

  // RD: a song the user paused mid-way counts as stuck and is reloaded or left while they are away.
  test('a song paused mid-way is left alone', () async {
    await player.seek(const Duration(seconds: 60));
    runZonedGuarded(() {
      for (var i = 0; i < 60; i++) {
        player.checkForStallMidSong();
      }
    }, (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(player.currentSong?.id, 'a');
    expect(player.position, const Duration(seconds: 60));
  });

  // RD: the mid-song check exists but the timer does not run it, so outside tests a stuck song stays stuck.
  test('the mid-song check runs on its own once a second', () async {
    late PlayerProvider timed;
    runZonedGuarded(() {
      timed = PlayerProvider(
        service,
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService(),
      );
    }, (_, __) {});
    timed.queue.addAll([song('a'), song('b')]);
    await timed.adoptTrackAt(0);
    await timed.seek(const Duration(seconds: 60));
    timed.debugSetPlaying(true);

    await Future<void>.delayed(const Duration(milliseconds: 16500));

    expect(timed.position, const Duration(seconds: 63));
    timed.dispose();
  }, timeout: const Timeout(Duration(seconds: 40)));
}
