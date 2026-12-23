import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/library_provider.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/recommendation_service.dart';
import 'package:musly/services/smart_shuffle.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../fake_queue_server.dart';
import '../test_helpers.dart';

class _Library extends LibraryProvider {
  _Library(SubsonicService s, this.songs) : super(s, MuslyAudioHandler());

  final List<Song> songs;

  @override
  List<Song> get cachedAllSongs => songs;
}

/// Smart Shuffle and the song radio in the player: what starts them, what keeps them going, what ends them.
void main() {
  initializeTestEnvironment();

  late FakeQueueServer server;
  late PlayerProvider player;
  late _Library library;

  setUp(() async {
    server = FakeQueueServer();
    await server.start();
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    final service = SubsonicService();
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
        TranscodingService());
    library = _Library(service, [
      for (var i = 0; i < 30; i++)
        Song(id: 's$i', title: 'T$i', artist: 'A${i % 6}', duration: 200),
    ]);
    player.setLibraryProvider(library);
  });

  tearDown(() async {
    player.dispose();
    await server.stop();
  });

  /// Runs [action], which loads audio that tests cannot play: the guarded zone absorbs that, and the queue
  /// and mode are in place before the load.
  Future<void> start(FutureOr<void> Function() action) async {
    runZonedGuarded(() => action(), (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  Set<String> ids() => player.queue.map((s) => s.id).toSet();

  // RD: the button plays a plain random shuffle, or nothing, instead of a queue that keeps itself going.
  test('Smart Shuffle starts a queue of picks from the library', () async {
    await start(player.smartShuffle);

    expect(player.isSmartShuffle, isTrue);
    expect(player.queue, hasLength(10));
    expect(ids(), hasLength(10));
  });

  // RD: a Smart Shuffle queue is topped up from the song radio, or not at all, so it ends after its first ten songs.
  test('tops up a Smart Shuffle queue with new picks as it runs low', () async {
    await start(player.smartShuffle);
    await start(() => player.adoptTrackAt(8));
    final first = ids();

    await start(player.skipNext);

    expect(player.queue, hasLength(20));
    expect(ids(), hasLength(20), reason: 'no song queued twice');
    expect(ids().containsAll(first), isTrue);
  });

  // RD: a skip within the queue counts as starting a new one, so the first skip ends Smart Shuffle.
  test('a skip keeps Smart Shuffle going', () async {
    await start(player.smartShuffle);
    // Without the gapless source a skip replays the queue through playSong, the path that could end it.
    player.debugGaplessSource = null;
    await start(() => player.skipToIndex(3));

    expect(player.isSmartShuffle, isTrue);
  });

  // RD: once a radio or Smart Shuffle has run, every later queue (an album, a playlist) is topped up by it when it ends.
  test('playing another queue ends Smart Shuffle and the song radio', () async {
    final album = library.songs.take(3).toList();

    await start(player.smartShuffle);
    await start(() => player.playSong(album.last, playlist: album));
    expect(player.isSmartShuffle, isFalse);

    await start(() => player.playSongWithRadio(library.songs[20]));
    expect(player.isRadioQueue, isTrue);
    await start(() => player.playSong(album.first, playlist: album));
    expect(player.isRadioQueue, isFalse);
  });

  // RD: the shuffle toggle makes skips jump at random within the Smart Shuffle queue, so the same ten songs come
  // round again and again and the queue rarely reaches its end, where the next picks are added.
  test(
      'plays Smart Shuffle in order with the shuffle toggle on, refilling instead of repeating',
      () async {
    // After the player's start-up, which loads the saved shuffle setting over anything set before it.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    player.toggleShuffle(forceValue: true);
    await start(player.smartShuffle);
    expect(player.shuffleEnabled, isTrue);

    final heard = [player.currentSong!.id];
    for (var i = 0; i < 14; i++) {
      // Without the gapless source a skip moves through playSong, which tests can follow; each playSong builds a
      // new one.
      player.debugGaplessSource = null;
      await start(player.skipNext);
      heard.add(player.currentSong!.id);
    }

    expect(heard.toSet(), hasLength(15), reason: 'no song twice: $heard');
    expect(player.queue.length, greaterThan(10));
  });

  // RD: turning shuffle on during Smart Shuffle reshuffles its queue, putting songs already heard back ahead of
  // the current one.
  test('keeps a Smart Shuffle queue in its order when shuffle is turned on',
      () async {
    await start(player.smartShuffle);
    final order = ids();
    final queued = player.queue.map((s) => s.id).toList();

    player.toggleShuffle(forceValue: true);

    expect(player.queue.map((s) => s.id).toList(), queued);
    expect(ids(), order);
  });

  // RD: the shuffle button skips a state, or reaching Smart Shuffle leaves the plain shuffle flag on, so the next
  // tap lands on Shuffle instead of Off; or turning Smart Shuffle off discards the queue that is playing.
  test(
      'the shuffle button steps off, shuffle, Smart Shuffle, then off with the queue kept',
      () async {
    // After the player's start-up, which loads the saved shuffle setting over anything set before it.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(player.shuffleState, ShuffleState.off);

    await player.cycleShuffle();
    expect(player.shuffleState, ShuffleState.shuffle);

    await start(player.cycleShuffle);
    expect(player.shuffleState, ShuffleState.smart);
    expect(player.queue, hasLength(10));
    final picks = ids();

    await player.cycleShuffle();
    expect(player.shuffleState, ShuffleState.off);
    expect(player.shuffleEnabled, isFalse);
    expect(ids(), picks);
  });

  // RD: Smart Shuffle started from the Library while shuffle is on shows as Smart Shuffle, but one tap only stops
  // the refill and leaves plain shuffle on.
  test('one tap turns off a Smart Shuffle started with shuffle on', () async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    player.toggleShuffle(forceValue: true);
    await start(player.smartShuffle);
    expect(player.shuffleState, ShuffleState.smart);

    await player.cycleShuffle();

    expect(player.shuffleState, ShuffleState.off);
  });

  // RD: Smart Shuffle reached from Shuffle leaves plain shuffle on underneath, so the next album played comes out
  // shuffled although the button last showed Smart Shuffle.
  test(
      'playing another queue after Smart Shuffle from the button leaves shuffle off',
      () async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await player.cycleShuffle();
    await start(player.cycleShuffle);
    expect(player.shuffleState, ShuffleState.smart);

    final album = library.songs.take(3).toList();
    await start(() => player.playSong(album.first, playlist: album));

    expect(player.shuffleState, ShuffleState.off);
  });

  Future<RecommendationService> listenedTo(List<Song> skipped) async {
    final rec = RecommendationService();
    await rec.initialize();
    addTearDown(rec.dispose);
    for (final s in skipped) {
      await rec.trackSkip(s);
    }
    player.setRecommendationService(rec);
    return rec;
  }

  // RD: Smart Shuffle leaves out only songs played to the end, so songs the user just skipped are offered again
  // in the next queue.
  test('leaves out the songs just skipped', () async {
    final skipped = library.songs.take(20).toList();
    await listenedTo(skipped);

    await start(player.smartShuffle);

    expect(player.queue, hasLength(10));
    expect(ids().intersection(skipped.map((s) => s.id).toSet()), isEmpty);
  });

  // RD: the cooldown leaves a library heard all through with nothing to play; or it lets back more heard songs
  // than the queue needs, or the ones heard last instead of those heard longest ago.
  test(
      'fills the queue from the songs heard longest ago, only as many as needed',
      () async {
    final heard = library.songs.take(25).toList();
    await listenedTo(heard);

    await start(player.smartShuffle);

    expect(player.queue, hasLength(10));
    final heardLast = heard.reversed.take(20).map((s) => s.id).toSet();
    expect(ids().intersection(heardLast), isEmpty,
        reason: 'five unheard songs and the five heard longest ago fill it');
  });

  // RD: only this device's listens are left out, so songs heard on the phone this week are queued on the desktop;
  // or the server's list is taken whole, songs heard before the week included.
  test('leaves out the songs heard on other devices this week', () async {
    final now = DateTime.now();
    server.recentlyHeard = [
      for (final s in library.songs.take(15))
        (id: s.id, at: now.subtract(const Duration(hours: 5))),
      (id: library.songs[20].id, at: now.subtract(const Duration(days: 8))),
    ];
    await listenedTo(const []);

    await start(player.smartShuffle);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(player.queue, hasLength(10));
    expect(ids().intersection(library.songs.take(15).map((s) => s.id).toSet()),
        isEmpty);
    // The server is asked for the week only (milliseconds since the epoch), not the whole history.
    final since = DateTime.fromMillisecondsSinceEpoch(
        int.parse(server.lastParams['getRecentlyHeard']!['since']!.single));
    expect(now.difference(since).inHours, inInclusiveRange(167, 169));
  });

  // RD: moving the slider only applies from the next refill, so the songs queued next ignore it; or it replaces
  // the playing song; or the position is not saved, and a restart puts the slider back in the middle.
  test(
      'moving the slider re-picks the songs after the current one, and is kept',
      () async {
    await start(player.smartShuffle);
    final playing = player.currentSong;

    await start(() => player.setSmartShuffleTaste(0));

    expect(player.currentSong, playing);
    expect(player.queue.first, playing);
    final upcoming = [
      for (final s in player.queue.skip(1))
        player.pickReasonOf(s.id) as ShufflePick
    ];
    expect(upcoming, isNotEmpty);
    expect(upcoming.every((r) => r.taste == 0), isTrue);

    final again = PlayerProvider(
        SubsonicService(),
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService());
    addTearDown(again.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(again.smartShuffleTaste, 0.0);
  });

  // RD: re-picking for the slider replaces every reason, so the song playing on loses why it came, or shows
  // the new slider's reason it was never picked by.
  test('moving the slider keeps why the current song came', () async {
    await start(player.smartShuffle);
    // As the audio player reports moving on to the next song.
    await start(() => player.adoptTrackAt(1));
    final playing = player.currentSong!;
    final why = player.pickReasonOf(playing.id);
    expect(why, isNotNull);

    await start(() => player.setSmartShuffleTaste(1));

    expect(player.currentSong, playing);
    expect(player.pickReasonOf(playing.id), same(why));
    expect((player.pickReasonOf(player.queue[1].id) as ShufflePick).taste, 1);
  });

  /// A library of [liked] songs (starred, or played over 20 times, alternately) and [others] that are neither,
  /// one of them played exactly 20 times; once the player has loaded its saved settings, which would otherwise
  /// land after the test sets its own.
  Future<List<Song>> exclusiveLibrary(int liked, int others) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final songs = [
      for (var i = 0; i < liked; i++)
        Song(
            id: 'l$i',
            title: 'L$i',
            artist: 'A${i % 6}',
            duration: 200,
            starred: i.isEven,
            playCount: i.isEven ? 0 : 21),
      for (var i = 0; i < others; i++)
        Song(
            id: 'o$i',
            title: 'O$i',
            artist: 'B${i % 6}',
            duration: 200,
            playCount: i == 0 ? 20 : 3),
    ];
    library = _Library(SubsonicService(), songs);
    player.setLibraryProvider(library);
    return songs;
  }

  // RD: the filter is skipped, or counts a song played 20 times as liked, so the mode plays the whole library; or
  // the picks follow the slider, left at its right end, so the same few most-liked songs come back every time; or
  // the mode is not saved, and a restart drops back to the plain slider.
  test(
      'Exclusive Liked picks only favourites and songs played over 20 times, '
      'and is kept', () async {
    await exclusiveLibrary(7, 20);
    await player.setExclusiveLiked(true);

    await start(player.smartShuffle);

    expect(ids(), {for (var i = 0; i < 7; i++) 'l$i'});
    expect(player.smartShuffleTaste, 1.0);
    for (final s in player.queue) {
      expect((player.pickReasonOf(s.id) as ShufflePick).taste,
          SmartShuffle.neutralTaste);
    }

    final again = PlayerProvider(
        SubsonicService(),
        StorageService(),
        FakeCastService(),
        UpnpService(),
        MuslyAudioHandler(),
        JukeboxService(),
        TranscodingService());
    addTearDown(again.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(again.exclusiveLiked, isTrue);
  });

  // RD: the week's rest still applies, so the liked songs heard most recently never come back while older ones
  // are left; the mode's point is hearing them again.
  test('Exclusive Liked brings back the songs heard this week', () async {
    final songs = await exclusiveLibrary(30, 0);
    final now = DateTime.now();
    server.recentlyHeard = [
      for (var i = 0; i < 30; i++)
        (id: songs[i].id, at: now.subtract(Duration(minutes: 30 + i))),
    ];
    await listenedTo(const []);
    await player.setExclusiveLiked(true);

    await start(player.smartShuffle);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // With the rest, only the ten heard longest ago (l20 to l29) could be picked. Picked at random, all ten
    // from them is one chance in C(30, 10), about 3e-8.
    expect(player.queue, hasLength(10));
    expect(
        ids().intersection({for (var i = 0; i < 20; i++) 'l$i'}), isNotEmpty);
  });

  // RD: a top-up leaves out the whole queue, songs already played included, so with a few dozen liked songs the
  // queue runs dry after one pass.
  test('Exclusive Liked tops up from songs the queue has already played',
      () async {
    await exclusiveLibrary(12, 10);
    await player.setExclusiveLiked(true);
    await start(player.smartShuffle);
    await start(() => player.adoptTrackAt(8));

    await start(player.skipNext);

    expect(player.queue, hasLength(20));
    expect(player.queue.every((s) => s.id.startsWith('l')), isTrue);
  });

  // RD: switching the mode applies only from the next top-up, so the ten songs already queued play on as if
  // nothing happened, in either direction.
  test(
      'entering or leaving Exclusive Liked re-picks the songs after the current one',
      () async {
    await exclusiveLibrary(7, 20);
    await start(player.smartShuffle);
    final playing = player.currentSong;

    await start(() => player.setExclusiveLiked(true));
    expect(player.currentSong, playing);
    expect(
        player.queue.skip(1).map((s) => s.id), everyElement(startsWith('l')));

    await start(() => player.setExclusiveLiked(false));
    expect(player.queue.skip(1).where((s) => s.id.startsWith('o')), isNotEmpty);
  });
}
