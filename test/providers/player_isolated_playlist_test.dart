import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/library_provider.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/isolated_playlists.dart';
import 'package:musly/services/jukebox_service.dart';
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

/// A queue played from an isolated playlist: its songs' listens and likes count only within it, and outside it
/// they stay out of the picks.
void main() {
  initializeTestEnvironment();

  // x0-x11 are a season's playlist, isolated; x2 is starred overall. s0-s5 are the rest of the library.
  final xmas = [for (var i = 0; i < 12; i++) 'x$i'];
  late FakeQueueServer server;
  late SubsonicService service;
  late PlayerProvider player;
  late IsolatedPlaylists isolated;
  late List<Song> library;

  setUp(() async {
    server = FakeQueueServer()
      ..queueState = true
      ..playlists = {
        'xmas': (songs: xmas, isolated: true),
        'mix': (songs: ['s0', 's1'], isolated: false),
      };
    await server.start();
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    service = SubsonicService();
    await service.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p'));
    player = PlayerProvider(service, StorageService(), FakeCastService(),
        UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());
    library = [
      for (var i = 0; i < 6; i++)
        Song(id: 's$i', title: 'S$i', artist: 'A$i', duration: 200),
      for (final id in xmas)
        Song(
            id: id,
            title: id,
            artist: 'X$id',
            duration: 200,
            starred: id == 'x2'),
    ];
    player.setLibraryProvider(_Library(service, library));
    isolated = IsolatedPlaylists(service);
    await isolated.refresh();
    player.setIsolatedPlaylists(isolated);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });

  tearDown(() async {
    player.dispose();
    await server.stop();
  });

  /// Runs [action], which loads audio that tests cannot play: the guarded zone absorbs that.
  Future<void> run(FutureOr<void> Function() action) async {
    player.debugGaplessSource = null;
    runZonedGuarded(() => action(), (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  Song song(String id) => library.firstWhere((s) => s.id == id);

  List<String> plays() => [
        for (final s in server.scrobbles)
          if (s['submission']?.single == 'true') s['id']!.single,
      ];

  /// Plays two short songs from [playlist], the first past its scrobble point (half of its 2 s), then the second.
  Future<void> hearFirstOfTwo(String playlist) async {
    final short = [
      Song(id: 'x0', title: 'X0', duration: 2),
      Song(id: 'x1', title: 'X1', duration: 2),
    ];
    await run(() => player.playSong(short[0],
        playlist: short, startIndex: 0, fromPlaylist: playlist));
    player.debugSetPlaying(true);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await run(() => player.playSong(short[1],
        playlist: short, startIndex: 1, keepRefill: true));
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // RD: a song heard from an isolated playlist is still sent as a play, so a season's music climbs the user's
  // most played and comes back in every mix for the rest of the year.
  test('a song heard from an isolated playlist is not sent as a play',
      () async {
    await hearFirstOfTwo('xmas');
    expect(plays(), isEmpty);

    await hearFirstOfTwo('mix');
    expect(plays(), ['x0'], reason: 'a playlist that is not isolated counts');
  });

  // RD: the heart stars the song as usual, so liking a carol in December makes it a favourite all year.
  test('the heart likes within the isolated playlist, without a star',
      () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));
    expect(player.currentLiked, isFalse);

    await player.toggleFavorite();

    expect(player.currentLiked, isTrue);
    final like = server.lastParams['unimouseLikeInPlaylist']!;
    expect((like['id']!.single, like['playlistId']!.single, like['liked']!.single),
        ('x0', 'xmas', 'true'));
    expect(server.lastParams.containsKey('star'), isFalse);
    expect(player.currentSong!.starred, isNot(true));
  });

  // RD: the heart shows the song's star in an isolated queue, so a song liked there shows unliked (and a tap
  // likes it again), and a starred one shows liked although nothing was liked there.
  test("the heart shows the song's like within the playlist", () async {
    server.listening['xmas'] = [
      {'id': 'x1', 'plays': 0, 'completes': 0, 'skips': 0, 'liked': true},
    ];
    await run(() => player.playSong(song('x1'),
        playlist: [song('x1'), song('x2')], startIndex: 0, fromPlaylist: 'xmas'));
    expect(player.currentLiked, isTrue);

    await run(() => player.playSong(song('x2'),
        playlist: [song('x1'), song('x2')], startIndex: 1, keepRefill: true));
    expect(player.currentLiked, isFalse, reason: 'starred, but not liked here');
  });

  // RD: Smart Shuffle on a queue from the playlist draws from the whole library, or ranks the playlist's songs
  // by the year's stars and skips, so the season's own favourites are not what it plays most.
  test('Smart Shuffle within the playlist picks its songs, by its own record',
      () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));
    // Liked and skipped on another device since the queue started: the picks ask again.
    server.listening['xmas'] = [
      {'id': 'x1', 'plays': 0, 'completes': 0, 'skips': 0, 'liked': true},
      {'id': 'x2', 'plays': 0, 'completes': 0, 'skips': 2, 'liked': false},
    ];
    await player.setSmartShuffleTaste(1);

    await run(player.smartShuffle);

    final queued = player.queue.map((s) => s.id).toList();
    expect(xmas.toSet().containsAll(queued), isTrue);
    expect(queued.length, greaterThan(2));
    expect(queued[1], 'x1', reason: 'liked here ranks first at the far right');
    expect(queued, isNot(contains('x2')),
        reason: 'skipped here, it ranks below the ten picked, whatever its star');
  });

  // RD: what was heard from the playlist this week is not kept out, so the same carols repeat day after day while
  // the rest of the playlist waits.
  test('Smart Shuffle within the playlist leaves out what was heard from it lately',
      () async {
    server.listening['xmas'] = [
      {
        'id': 'x5',
        'plays': 1,
        'completes': 1,
        'skips': 0,
        'liked': false,
        'lastHeard': DateTime.now()
            .subtract(const Duration(hours: 1))
            .toUtc()
            .toIso8601String(),
      },
    ];
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));

    await run(player.smartShuffle);

    expect(player.queue.map((s) => s.id), isNot(contains('x5')));
  });

  // RD: the playlist's songs are picked like any other outside it, so after the season they keep turning up,
  // unheard as far as the rest of the library knows and so explored first.
  test("outside the playlist, Smart Shuffle leaves out its songs unless starred",
      () async {
    await run(() => player.smartShuffle(wholeLibrary: true));

    final queued = player.queue.map((s) => s.id).toSet();
    expect(queued.intersection(xmas.toSet()), {'x2'},
        reason: 'only the starred one, of the seven songs there are to pick');
  });

  // RD: the library's Smart Shuffle keeps the queue's playlist, so pressing it after the season stays within the
  // carols, and its listens are still kept apart.
  test("the library's Smart Shuffle leaves the playlist", () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));
    expect(player.isolatedPlaylist, 'xmas');

    await run(() => player.smartShuffle(wholeLibrary: true));

    expect(player.isolatedPlaylist, isNull);
  });

  // RD: song radio adds whatever the server finds similar, so a song of the library seeds a radio of carols in
  // July.
  test("song radio leaves out an isolated playlist's songs", () async {
    server.similarIds = ['x3', 's1'];
    await run(() => player.playSong(song('s0'), playlist: [song('s0')]));
    player.debugRefill = QueueRefill.radio;

    await run(player.skipNext);

    expect(player.queue.map((s) => s.id), ['s0', 's1']);
  });

  // RD: a radio started from the playlist's queue keeps its playlist, so the radio's songs are kept apart too.
  test('a song radio leaves the playlist', () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));

    await run(() => player.playSongWithRadio(song('s0')));

    expect(player.isolatedPlaylist, isNull);
  });

  // RD: the playlist is not saved with the queue, or not taken from another device's, so a queue resumed after a
  // restart, or on the phone, counts its carols everywhere.
  test('the playlist goes with the queue to another device', () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));
    player.debugSetPlaying(true);
    await run(player.pause);
    final state = server.saves.last['unimouseState']!.single;
    expect(state, contains('"playlist":"xmas"'));

    server.saveFromOtherDevice('other', ['x1'], 0, 0,
        state: '{"refill":"none","playlist":"xmas"}');
    final other = PlayerProvider(service, StorageService(), FakeCastService(),
        UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());
    addTearDown(other.dispose);
    other.setIsolatedPlaylists(isolated);
    await other.adoptRemoteQueue();

    expect(other.isolatedPlaylist, 'xmas');
  });

  // RD: the playlist is not kept with the queue on the device, so after a restart the carols resumed count
  // everywhere.
  test('the playlist is kept with the queue across a restart', () async {
    await run(() => player.playSong(song('x0'),
        playlist: [song('x0')], startIndex: 0, fromPlaylist: 'xmas'));
    await Future<void>.delayed(const Duration(milliseconds: 400));

    final again = PlayerProvider(service, StorageService(), FakeCastService(),
        UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());
    addTearDown(again.dispose);
    again.setIsolatedPlaylists(isolated);
    await again.queueRestored;

    expect(again.isolatedPlaylist, 'xmas');
  });

  // RD: the record is fetched only when the queue starts, so a queue restored at launch, before the list of
  // isolated playlists arrives, shows every song unliked for the whole session.
  test("a queue's likes show once the list of isolated playlists arrives",
      () async {
    server.listening['xmas'] = [
      {'id': 'x1', 'plays': 0, 'completes': 0, 'skips': 0, 'liked': true},
    ];
    final late = IsolatedPlaylists(service);
    final fresh = PlayerProvider(service, StorageService(), FakeCastService(),
        UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());
    addTearDown(fresh.dispose);
    fresh.setIsolatedPlaylists(late);
    fresh.debugGaplessSource = null;
    runZonedGuarded(
        () => fresh.playSong(song('x1'),
            playlist: [song('x1')], startIndex: 0, fromPlaylist: 'xmas'),
        (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(fresh.currentLiked, isFalse, reason: 'not known as isolated yet');

    await late.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(fresh.currentLiked, isTrue);
  });

  // RD: the report names the playlist under another parameter than the server reads, so every listen from it
  // counts everywhere, and the server never says so.
  test('a report from an isolated playlist names it as the server reads it',
      () async {
    await service.reportPlayback('x0', 'stopped', Duration.zero,
        playlistId: 'xmas');

    expect(server.lastParams['reportPlayback']!['unimousePlaylistId'], ['xmas']);
  });

  // RD: the first import is dated by the songs Smart Shuffle draws from, so a playlist (or a filter) whose songs
  // were all added together looks like the first import, and its new songs get no boost.
  test("Smart Shuffle dates the first import by the whole library, not the playlist's songs",
      () async {
    final now = DateTime.now();
    for (var i = 0; i < library.length; i++) {
      library[i] = library[i].copyWith(
          created: library[i].id.startsWith('x')
              ? now.subtract(const Duration(days: 1))
              : DateTime(2026, 11, 12));
    }
    await run(() => player.playSong(library.firstWhere((s) => s.id == 'x0'),
        playlist: [library.firstWhere((s) => s.id == 'x0')],
        startIndex: 0,
        fromPlaylist: 'xmas'));

    await run(player.smartShuffle);

    final next = player.pickReasonOf(player.queue[1].id) as ShufflePick;
    expect(next.newBoost, greaterThan(1.4));
  });
}
