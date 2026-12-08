import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/library_provider.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/song_scores.dart';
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

/// What Smart Shuffle may pick by the server's song scores: the kids' mix, and the car.
void main() {
  initializeTestEnvironment();

  // s0-s3 fit the kids and the car; s4 (not positive) and s5 (not happy) the car only; s6 neither (extreme
  // metal, though happy and positive); s7 the kids only (happy, with a loud burst, which the kids' rule does not
  // weigh); s8-s11 have no scores. With 10 picks from 12 songs, an unfiltered queue must hold songs from s6-s11.
  const kids = {'s0', 's1', 's2', 's3', 's7'};
  const car = {'s0', 's1', 's2', 's3', 's4', 's5'};
  final scores = {
    for (final id in ['s0', 's1', 's2', 's3'])
      id: {'extremeMetal': 0.01, 'burst': 3.0, 'happy': 0.8, 'valence': 7.0},
    's4': {'extremeMetal': 0.02, 'burst': 5.0, 'happy': 0.8, 'valence': 4.5},
    's5': {'extremeMetal': 0.02, 'burst': 5.0, 'happy': 0.2, 'valence': 6.5},
    's6': {'extremeMetal': 0.4, 'burst': 2.0, 'happy': 0.8, 'valence': 7.0},
    's7': {'extremeMetal': 0.01, 'burst': 20.0, 'happy': 0.6, 'valence': 6.5},
  };

  late FakeQueueServer server;
  late SubsonicService service;
  late PlayerProvider player;
  late SongScores songScores;

  setUp(() async {
    server = FakeQueueServer()..songScores = scores;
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
    player.setLibraryProvider(_Library(service, [
      for (var i = 0; i < 12; i++)
        Song(id: 's$i', title: 'T$i', artist: 'A$i', duration: 200),
    ]));
    songScores = SongScores(service);
    await songScores.refresh();
    player.setSongScores(songScores);
  });

  tearDown(() async {
    player.dispose();
    await server.stop();
  });

  /// Runs [action], which loads audio that tests cannot play: the guarded zone absorbs that.
  Future<void> start(FutureOr<void> Function() action) async {
    runZonedGuarded(() => action(), (_, __) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  Set<String> queued() => player.queue.map((s) => s.id).toSet();

  // RD: the kids' mix draws from the whole library, or takes a song without scores for fit, so a death-metal
  // or unanalysed song plays in the living room.
  test("the kids' mix picks only songs scored as fit for kids", () async {
    await start(() => player.smartShuffle(mix: SmartMix.kids));

    expect(player.smartMix, SmartMix.kids);
    expect(queued(), isNotEmpty);
    expect(kids.containsAll(queued()), isTrue);
  });

  // RD: the car is not consulted, or a song without scores is taken for safe, so a scream or a loud burst
  // plays while driving.
  test('in the car, Smart Shuffle leaves out songs not scored as safe',
      () async {
    player.setActiveContexts(['car']);

    await start(player.smartShuffle);

    expect(queued(), isNotEmpty);
    expect(car.containsAll(queued()), isTrue);
  });

  // RD: the songs Smart Shuffle queued before the car started still play in it, so the next song can be the
  // death metal picked at home.
  test('the car starting re-picks the songs queued after the current one',
      () async {
    await start(player.smartShuffle);
    final playing = player.currentSong!;
    expect(car.containsAll(queued()), isFalse,
        reason: 'an unfiltered queue holds songs the car would not');

    await start(() => player.setActiveContexts(['car']));

    expect(player.currentSong, playing);
    expect(car.containsAll(queued().difference({playing.id})), isTrue);
  });

  // RD: the mix chosen once sticks, so the shuffle button starts the kids' mix again for the adults, from songs
  // they did not ask to be limited to.
  test('the shuffle button starts Smart Shuffle over the whole library',
      () async {
    await start(() => player.smartShuffle(mix: SmartMix.kids));
    await start(player.cycleShuffle); // smart -> off
    await start(player.cycleShuffle); // off -> shuffle
    await start(player.cycleShuffle); // shuffle -> smart

    expect(player.smartMix, SmartMix.all);
    expect(car.containsAll(queued()), isFalse);
  });

  // RD: the scores are only fetched, never kept, so a phone that starts without signal (in the car) has none,
  // and either filters nothing or keeps every song out.
  test('scores kept on the device are used when the server cannot be reached',
      () async {
    await server.stop();
    // A fresh start: nothing asked of the server yet in this run, so even its extensions cannot be looked up.
    final restarted = SubsonicService();
    await restarted.configure(service.config!);
    final offline = SongScores(restarted);

    await offline.refresh();

    expect(offline.available, isTrue);
    expect(offline['s7']?.carSafe, isFalse);
    expect(offline['s0']?.forKids, isTrue);
    await server.start();
  });

  // RD: the scores kept for one server are used for another, so its songs are filtered by scores that are
  // not theirs (or the kids' mix is offered with nothing to draw from).
  test("another server's songs are not filtered by this server's scores",
      () async {
    final elsewhere = FakeQueueServer();
    await elsewhere.start();
    final other = SubsonicService();
    await other.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${elsewhere.port}',
        username: 'u',
        password: 'p'));
    final scoresThere = SongScores(other);

    await scoresThere.refresh();

    expect(scoresThere.available, isFalse);
    await elsewhere.stop();
  });
}
