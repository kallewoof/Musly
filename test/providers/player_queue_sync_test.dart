import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/pick_reason.dart';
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

/// How the player drives play-queue sync: what it adopts, and what it pushes when.
void main() {
  initializeTestEnvironment();

  late FakeQueueServer server;
  late PlayerProvider player;

  Song song(String id) => Song(id: id, title: 'T-$id', duration: 200);

  Future<PlayerProvider> playerWith(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    await StorageService().init();
    final service = SubsonicService();
    await service.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p'));
    final p = PlayerProvider(
      service,
      StorageService(),
      FakeCastService(),
      UpnpService(),
      MuslyAudioHandler(),
      JukeboxService(),
      TranscodingService(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return p;
  }

  /// The songs submitted as plays (not "now playing" notices).
  List<String> plays() => [
        for (final s in server.scrobbles)
          if (s['submission']?.single == 'true') s['id']!.single,
      ];

  /// Lets an unawaited push reach the fake server.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 200));

  setUp(() async {
    server = FakeQueueServer();
    await server.start();
  });

  tearDown(() async {
    player.dispose();
    await server.stop();
  });

  // RD: adoption replaces the queue but keeps this device's position, so play resumes the phone's song
  // from wherever this device last stopped.
  test('adopting a remote queue lands on its song and position', () async {
    player = await playerWith({});
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b', 'c'], 1, 61000);

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.queue.map((s) => s.id), ['a', 'b', 'c']);
    expect(player.currentSong?.id, 'b');
    expect(player.position, const Duration(seconds: 61));
  });

  // RD: the adopted song is timed from 0, so finishing a song the phone played most of counts as a skip here,
  // and as no play anywhere.
  test('an adopted song counts as heard up to its position', () async {
    player = await playerWith({});
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 0, 199000);
    expect(await player.adoptRemoteQueue(), isTrue);

    runZonedGuarded(
        () => unawaited(player.playSong(song('b'),
            playlist: player.queue, startIndex: 1)),
        (_, __) {});
    await settle();

    expect(player.lastLeft?.id, 'a');
    expect(player.lastLeft?.heard,
        greaterThanOrEqualTo(const Duration(seconds: 199)));
    expect(plays(), contains('a'));
  });

  // RD: the song a sync moves this device away from is judged here, so a song paused part-way is counted as a
  // play, or as a skip, though the other device carried on with the listening.
  test('the song a sync leaves is neither a play nor a skip here', () async {
    player = await playerWith({});
    player.queue.add(Song(id: 'x', title: 'X', duration: 2));
    await player.adoptTrackAt(0);
    player.debugSetPlaying(true);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    player.debugSetPlaying(false);
    // Pushed, as going to the background does: an unsent change of this device's would win over the sync.
    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    await settle();
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 0, 0);

    expect(await player.adoptRemoteQueue(), isTrue);
    await settle();

    expect(player.lastLeft?.id, 'x');
    expect(player.lastLeft?.unjudged, isTrue);
    expect(plays(), isEmpty);
  });

  // RD: adopting the other device's queue keeps this device's radio or Smart Shuffle, so the adopted queue is
  // topped up with songs neither device chose.
  test('adopting a remote queue ends a radio or Smart Shuffle running here',
      () async {
    player = await playerWith({});
    player.debugRefill = QueueRefill.smartShuffle;
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b', 'c'], 1, 61000);

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.isSmartShuffle, isFalse);
  });

  /// Pushes this device's queue (a, b; on b) the way going to the background does, and returns the state
  /// sent with it, or null when none was.
  Future<Map<String, dynamic>?> pushedState() async {
    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    await settle();
    final state = server.saves.last['unimouseState']?.single;
    return state == null ? null : jsonDecode(state) as Map<String, dynamic>;
  }

  // RD: the queue is pushed without how it is played, so a device that adopts it plays the songs in order and
  // stops at the end, though this one was in Smart Shuffle.
  test('pushes the shuffle setting, refill and reasons with the queue',
      () async {
    server.queueState = true;
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    player.debugRefill = QueueRefill.smartShuffle;
    player.toggleShuffle(forceValue: true);

    final state = await pushedState();

    expect((state?['refill'], state?['shuffle']), ('smartShuffle', true));
    expect(state?['mix'], 'all');
    expect(state?['reasons'], isA<Map<String, dynamic>>());
  });

  // RD: every pick reason a long Smart Shuffle session gathered is sent with the queue, past the server's 64 KiB
  // limit on its state, so the server refuses the whole queue and the other device never gets the latest song;
  // or the reasons kept are the oldest, not the upcoming and most recent songs'.
  test('a long queue goes through, its upcoming songs\' reasons first',
      () async {
    server.queueState = true;
    final queue = [for (var i = 0; i < 1000; i++) song('s$i')];
    final reason = const ShufflePick(
            plays: 12,
            completes: 7,
            skips: 2,
            starred: true,
            artistMean: 0.61803398875,
            draw: 0.73205080757,
            typical: 0.64575131106,
            taste: 0.5,
            rank: 0.73205080757)
        .toJson();
    player = await playerWith({
      'persistent_queue': jsonEncode([for (final s in queue) s.toJson()]),
      'persistent_queue_index': 800,
      'persistent_queue_song_id': 's800',
      'persistent_queue_position_ms': 0,
      'persistent_queue_refill': 'smartShuffle',
      'persistent_queue_reasons':
          jsonEncode({for (final s in queue) s.id: reason}),
    });
    await player.adoptTrackAt(800);

    final state = await pushedState();

    expect(server.saves.last['id'], hasLength(1000));
    expect(server.saves.last['currentIndex'], ['800']);
    final sent = server.saves.last['unimouseState']!.single;
    expect(utf8.encode(sent).length, lessThan(64 * 1024));
    final reasons = (state!['reasons'] as Map).keys.toSet();
    expect(reasons, containsAll(['s800', 's801', 's999', 's799']));
    expect(reasons, isNot(contains('s0')));
  });

  // RD: turning shuffle off changes no song or position, so nothing marks the queue changed, and a device that
  // adopts it shuffles a queue this device plays in order.
  test('turning shuffle off is pushed', () async {
    server.queueState = true;
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    player.toggleShuffle(forceValue: true);
    await pushedState();

    player.toggleShuffle(forceValue: false);

    expect((await pushedState())?['shuffle'], false);
  });

  // RD: the repeat mode is not sent, or a change of it alone marks nothing changed, so the desktop that takes
  // over the phone's queue plays on in its own repeat mode, not the repeat-one the phone was looping the song in.
  test('changing the repeat mode is pushed with the queue', () async {
    server.queueState = true;
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await pushedState();

    player.setRepeatMode(RepeatMode.one);

    expect((await pushedState())?['repeat'], 'one');
  });

  // RD: the slider's position stays on the device that set it, so the desktop that takes over the phone's queue
  // plays songs picked toward favourites while its own slider shows "new", and tops the queue up from its own.
  test('the Smart Shuffle slider goes with the queue, and is taken over',
      () async {
    server.queueState = true;
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await pushedState();

    await player.setSmartShuffleTaste(0.78);
    expect((await pushedState())?['taste'], 0.78);

    final other = await playerWith({});
    addTearDown(other.dispose);
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 1, 0,
        state: jsonEncode({'taste': 0.2}));
    expect(await other.adoptRemoteQueue(), isTrue);
    expect(other.smartShuffleTaste, 0.2);
    expect(await StorageService().getSmartShuffleTaste(), 0.2);
  });

  // RD: Exclusive Liked stays on the device that entered it, so the desktop that takes over the phone's queue tops
  // it up from the whole library while showing the slider.
  test('Exclusive Liked goes with the queue, and is taken over', () async {
    server.queueState = true;
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await pushedState();

    await player.setExclusiveLiked(true);
    expect((await pushedState())?['exclusive'], isTrue);

    final other = await playerWith({});
    addTearDown(other.dispose);
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 1, 0,
        state: jsonEncode({'exclusive': true}));
    expect(await other.adoptRemoteQueue(), isTrue);
    expect(other.exclusiveLiked, isTrue);
    expect(await StorageService().getExclusiveLiked(), isTrue);
  });

  // RD: the state is sent to every server, so a server that does not know it (upstream navidrome, gonic) is
  // sent a parameter it may refuse, failing every queue save.
  test('sends no state to a server without the extension', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);

    expect(await pushedState(), isNull);
    expect(server.saves.last['id'], ['a', 'b']);
  });

  // RD: adoption drops the other device's state, so the queue taken over from the phone's Smart Shuffle plays out
  // and stops here, without its "why", and with this device's shuffle setting; or the kids' mix taken over tops
  // itself up from the whole library.
  test('adopting a queue plays it as the other device did', () async {
    player = await playerWith({});
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b', 'c'], 1, 0,
        state: jsonEncode({
          'shuffle': true,
          'refill': 'smartShuffle',
          'mix': 'kids',
          'reasons': {'b': const TopHitPick(7).toJson()},
        }));

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.smartMix, SmartMix.kids);
    expect(player.shuffleState, ShuffleState.smart);
    expect(player.shuffleEnabled, isTrue);
    expect((player.currentPickReason as TopHitPick).plays, 7);
  });

  // RD: adoption leaves this device's repeat mode, so the song the phone looped plays once here and moves on;
  // or the mode is applied but not saved, and a restart brings the old one back.
  test('adopting a queue takes its repeat mode, and keeps it', () async {
    player = await playerWith({});
    player.setRepeatMode(RepeatMode.all);
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 1, 0,
        state: jsonEncode({'repeat': 'one'}));

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.repeatMode, RepeatMode.one);
    expect(await StorageService().getRepeatMode(), RepeatMode.one.index);
  });

  // RD: a queue saved without state (the web UI, an older Musly) turns this device's shuffle off, or moves its
  // Smart Shuffle slider, settings the user chose here.
  test('a queue saved without state leaves the shuffle settings alone',
      () async {
    player = await playerWith({});
    player.toggleShuffle(forceValue: true);
    await player.setSmartShuffleTaste(0.9);
    server.saveFromOtherDevice('Navidrome UI', ['a', 'b'], 0, 0);

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.shuffleEnabled, isTrue);
    expect(player.isSmartShuffle, isFalse);
    expect(player.smartShuffleTaste, 0.9);
  });

  // RD: a queue saved without state (the web UI, an older Musly) resets this device's repeat mode, a setting the
  // user chose here.
  test('a queue saved without state leaves the repeat mode alone', () async {
    player = await playerWith({});
    player.setRepeatMode(RepeatMode.one);
    server.saveFromOtherDevice('Navidrome UI', ['a', 'b'], 0, 0);

    expect(await player.adoptRemoteQueue(), isTrue);

    expect(player.repeatMode, RepeatMode.one);
  });

  // RD: play() resumes the local queue without asking the server, so pressing play on the desktop ignores
  // where the phone stopped.
  test('play adopts the remote queue before resuming', () async {
    player = await playerWith({});
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 1, 30000);

    // There is no audio backend in tests: loading the track fails inside just_audio's own futures, which
    // the guarded zone absorbs. The adoption play() starts with completes before that.
    runZonedGuarded(() => unawaited(player.play()), (_, __) {});
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.position, const Duration(seconds: 30));
  });

  // RD: going to the background saves the queue locally but never flushes it, so a phone pocketed right
  // after a seek keeps its stop position to itself.
  test('going to the background pushes the position after a seek', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await player.seek(const Duration(seconds: 42));

    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    await settle();

    expect(server.saves, isNotEmpty);
    final save = server.saves.last;
    expect(save['id'], ['a', 'b']);
    expect(save['currentIndex'], ['1']);
    expect(save['position'], ['42000']);
  });

  // RD: pause leaves the change for the periodic tick, and a desktop window never goes to the background,
  // so pausing on the desktop and picking up the phone resumes from up to 30 s earlier.
  test('pause pushes immediately', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    player.debugSetPlaying(true);

    runZonedGuarded(() => unawaited(player.pause()), (_, __) {});
    await settle();

    expect(server.saves, isNotEmpty);
    expect(server.saves.last['currentIndex'], ['1']);
  });

  // RD: after the server answers, adoption re-checks only whether music is playing, so a song the user
  // picked while it waited is replaced by the other device's queue.
  test('a song picked while the server is asked is not replaced', () async {
    player = await playerWith({});
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b'], 1, 30000);
    server.getDelay = const Duration(milliseconds: 300);

    final adopting = player.adoptRemoteQueue();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    runZonedGuarded(
        () =>
            unawaited(player.playSong(song('mine'), playlist: [song('mine')])),
        (_, __) {});

    expect(await adopting, isFalse);
    expect(player.currentSong?.id, 'mine');
  });

  // RD: tapping the paused current song resumes through play(), which adopts the other device's queue,
  // so the song the user explicitly picked is not the one that plays.
  test('tapping the paused current song does not adopt', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    // Sent first, so the other device's save below is the newer one and adoption is on the table.
    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    await settle();
    server.saveFromOtherDevice('Musly-ios-other', ['x'], 0, 30000);

    runZonedGuarded(() => unawaited(player.playSong(song('b'))), (_, __) {});
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.queue.map((s) => s.id), ['a', 'b']);
  });

  // RD: pause marks the queue whether or not anything played, so a media key on a device that only
  // restored its queue pushes that queue over the one the phone left.
  test('pausing a player that was not playing pushes nothing', () async {
    player = await playerWith({
      'persistent_queue': jsonEncode([song('old').toJson()]),
      'persistent_queue_index': 0,
      'persistent_queue_song_id': 'old',
      'persistent_queue_position_ms': 5000,
    });

    runZonedGuarded(() => unawaited(player.pause()), (_, __) {});
    await settle();

    expect(server.saves, isEmpty);
  });

  // RD: stop resets the position before the queue is marked, so another device resumes the track from
  // the start instead of where it stopped.
  test('stop pushes the position it stopped at', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await player.seek(const Duration(seconds: 42));
    player.debugSetPlaying(true);

    runZonedGuarded(() => unawaited(player.stop()), (_, __) {});
    await settle();

    expect(server.saves, isNotEmpty);
    expect(server.saves.last['position'], ['42000']);
  });

  // RD: closing the desktop window quits without a lifecycle change, so the position played to is saved
  // nowhere and the next start, here or on another device, begins the song at 0:00.
  test('closing the app while playing saves and pushes the position', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    await player.seek(const Duration(seconds: 42));
    player.debugSetPlaying(true);

    expect(await player.didRequestAppExit(), AppExitResponse.exit);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('persistent_queue_position_ms'), 42000);
    expect(prefs.getString('persistent_queue_song_id'), 'b');
    expect(server.saves, isNotEmpty);
    expect(server.saves.last['position'], ['42000']);
  });

  // RD: the exit handler marks whatever queue is loaded, so closing a device that only restored its queue
  // pushes it over the one the phone left.
  test('closing the app without playing pushes nothing', () async {
    player = await playerWith({
      'persistent_queue': jsonEncode([song('old').toJson()]),
      'persistent_queue_index': 0,
      'persistent_queue_song_id': 'old',
      'persistent_queue_position_ms': 5000,
    });

    expect(await player.didRequestAppExit(), AppExitResponse.exit);

    expect(server.saves, isEmpty);
  });

  List<dynamic> savedQueue(SharedPreferences prefs) =>
      jsonDecode(prefs.getString('persistent_queue')!) as List<dynamic>;

  // RD: the star changes only the in-memory current song, so the queue restored at the next start shows it
  // unstarred although the server has the star.
  test('a star on the playing song is in the saved queue', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b')]);
    await player.adoptTrackAt(1);
    // The track change's own debounced save lands first, so only the star's save can carry the star.
    await Future<void>.delayed(const Duration(milliseconds: 400));

    await player.toggleFavorite();
    await settle();

    expect(player.queue[1].starred, isTrue);
    final saved = savedQueue(await SharedPreferences.getInstance());
    expect((saved[1] as Map)['id'], 'b');
    expect((saved[1] as Map)['starred'], isTrue);
  });

  // RD: starring a song from a list updates only the now-playing song, so the same song further down the
  // queue, and the next restart, show it unstarred.
  test('a star from a list reaches every queue copy of the song', () async {
    player = await playerWith({});
    player.queue.addAll([song('a'), song('b'), song('a')]);
    await player.adoptTrackAt(1);
    await Future<void>.delayed(const Duration(milliseconds: 400));

    await player.toggleFavoriteForSong(song('a'));
    await settle();

    expect(player.queue.where((s) => s.id == 'a').map((s) => s.starred),
        [true, true]);
    final saved = savedQueue(await SharedPreferences.getInstance());
    expect((saved[0] as Map)['starred'], isTrue);
  });

  // RD: the star is saved by marking the queue changed, so starring on a device that only restored its queue
  // pushes that queue over the one the phone left.
  test('a star does not push the queue', () async {
    player = await playerWith({
      'persistent_queue': jsonEncode([song('old').toJson()]),
      'persistent_queue_index': 0,
      'persistent_queue_song_id': 'old',
      'persistent_queue_position_ms': 5000,
    });

    await player.toggleFavorite();
    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    await settle();

    expect(player.currentSong?.starred, isTrue);
    expect(server.saves, isEmpty);
  });

  // RD: the idle player's position report of 0 at startup overwrites the restored position, so the app
  // reopens on the right song at 0:00 and play starts the song over.
  test('the restored position survives startup', () async {
    player = await playerWith({
      'persistent_queue': jsonEncode([song('a').toJson(), song('b').toJson()]),
      'persistent_queue_index': 1,
      'persistent_queue_song_id': 'b',
      'persistent_queue_position_ms': 26000,
    });
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.position, const Duration(seconds: 26));
  });

  // RD: the lifecycle handler marks the queue restored at launch as changed, so a device opened but never
  // played overwrites the queue the phone left on the server.
  test('a queue that was only restored is never pushed', () async {
    player = await playerWith({
      'persistent_queue': jsonEncode([song('old').toJson()]),
      'persistent_queue_index': 0,
      'persistent_queue_song_id': 'old',
      'persistent_queue_position_ms': 5000,
    });
    expect(player.currentSong?.id, 'old');

    player.didChangeAppLifecycleState(AppLifecycleState.paused);
    player.didChangeAppLifecycleState(AppLifecycleState.inactive);
    await settle();

    expect(server.saves, isEmpty);
  });

  // RD: a fresh start restores this device's saved queue and leaves it at that, so the desktop shows the song it
  // played last, not the one the phone is on; or the restore finishes after the adoption and overwrites it.
  test('a fresh start shows the queue another device left', () async {
    server.saveFromOtherDevice('Musly-ios-other', ['a', 'b', 'c'], 1, 61000);
    SharedPreferences.setMockInitialValues({
      'persistent_queue':
          jsonEncode([song('x0').toJson(), song('x1').toJson()]),
      'persistent_queue_index': 0,
      'persistent_queue_song_id': 'x0',
      'persistent_queue_position_ms': 5000,
    });
    await StorageService().init();
    final service = SubsonicService();
    await service.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p'));
    // Called at once, as the start-up adopter can be: the saved queue is still being restored.
    player = PlayerProvider(
        service,
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService());
    await player.adoptRemoteQueueAtStart();
    await settle();

    expect(player.currentSong?.id, 'b');
    expect(player.position, const Duration(seconds: 61));
  });
}
