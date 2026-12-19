import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/song.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/playback_reporter.dart';
import 'package:musly/services/recommendation_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

class _Player extends PlayerProvider {
  _Player()
      : super(
            SubsonicService(),
            StorageService(),
            FakeCastService(),
            UpnpService(),
            MuslyAudioHandler(),
            JukeboxService(),
            TranscodingService());

  Song? song;
  bool playing = false;
  Duration pos = Duration.zero;
  ({String id, Duration heard, bool unjudged})? left;
  int serial = 0;
  String? source;
  final isolated = <String>{};

  @override
  Song? get currentSong => song;
  @override
  int get listenSerial => serial;
  @override
  bool get isPlaying => playing;
  @override
  Duration get position => pos;
  @override
  ({String id, Duration heard, bool unjudged})? get lastLeft => left;
  @override
  String? get queueSource => source;
  @override
  String? isolatedOrNull(String? playlistId) =>
      isolated.contains(playlistId) ? playlistId : null;

  void show({Song? song, bool? playing, int? seconds, bool clearSong = false}) {
    if (song != null || clearSong) this.song = song;
    if (playing != null) this.playing = playing;
    if (seconds != null) pos = Duration(seconds: seconds);
    notifyListeners();
  }
}

/// The taste model, recording the verdicts it is given.
class _Taste extends RecommendationService {
  final verdicts = <String>[];

  /// The songs this device heard a moment ago.
  final justHeard = <String>{};

  @override
  bool heardWithin(String songId, Duration span) => justHeard.contains(songId);

  @override
  Future<void> trackSkip(Song song, {int secondsPlayed = 0}) async =>
      verdicts.add('skip ${song.id} $secondsPlayed');

  @override
  Future<void> trackSongPlay(Song song,
          {int durationPlayed = 0, bool completed = false}) async =>
      verdicts.add(
          '${completed ? 'finished' : 'partial'} ${song.id} $durationPlayed');
}

class _Server extends SubsonicService {
  final reports = <String>[];
  Set<String> extensions = {'playbackReport'};

  @override
  bool get isConfigured => true;
  @override
  Future<Set<String>> openSubsonicExtensions() async => extensions;
  // A stop answers slowly, as over a real network, so reports sent side by side would land out of order.
  @override
  Future<void> reportPlayback(String id, String state, Duration position,
      {String? playlistId}) async {
    if (state == 'stopped') {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    reports.add('$state $id ${position.inSeconds}'
        '${playlistId == null ? '' : ' in $playlistId'}');
  }
}

void main() {
  initializeTestEnvironment();

  final a = Song(id: 'a', title: 'A', duration: 200);
  final b = Song(id: 'b', title: 'B', duration: 180);
  late _Player player;
  late _Server server;
  late _Taste taste;

  setUp(() {
    player = _Player();
    server = _Server();
    taste = _Taste();
    PlaybackReporter(player, server, recommendations: taste).start();
  });

  tearDown(() => player.dispose());

  Future<void> settled() =>
      Future<void>.delayed(const Duration(milliseconds: 100));

  // RD: leaving a playing song is not reported, or the next song's start overtakes it, so the server never counts a skip.
  test(
      'reports a song left while playing as stopped, before the next one starts',
      () async {
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 30);
    player.show(song: b, seconds: 0);
    await settled();

    expect(server.reports, ['starting a 0', 'stopped a 30', 'starting b 0']);
  });

  // RD: the reports leave out the playlist, or only the stop carries it, so the server counts a season's song as
  // played and skipped overall, and this device's taste model learns it as well.
  test('reports a listen from an isolated playlist there, and not to the taste model',
      () async {
    player.isolated.add('xmas');
    player.source = 'xmas';
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 30);
    player.show(song: b, seconds: 0);
    await settled();

    expect(server.reports,
        ['starting a 0 in xmas', 'stopped a 30 in xmas', 'starting b 0 in xmas']);
    expect(taste.verdicts, isEmpty);
  });

  // RD: the playlist is read when the listen ends, so the carol left for a new queue is counted overall, and the
  // new queue's first song in the carols' playlist.
  test('a listen keeps the playlist it started in when a new queue replaces it',
      () async {
    player.isolated.add('xmas');
    player.source = 'xmas';
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 30);
    player.source = null;
    player.show(song: b, seconds: 0);
    await settled();

    expect(server.reports,
        ['starting a 0 in xmas', 'stopped a 30 in xmas', 'starting b 0']);
    expect(taste.verdicts, isEmpty);
  });

  // RD: a song starting over on repeat is still the same song, so the reporter sees no change: the listen that
  // ended is never judged and the next one never announced, and a song looped for an hour logs nothing; or every
  // update after the loop is taken for another one.
  test('judges each loop of a song on repeat as a listen of its own', () async {
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 199);
    player.left = (id: 'a', heard: const Duration(seconds: 200), unjudged: false);
    player.serial++;
    player.show(seconds: 0);
    player.show(seconds: 30);
    await settled();

    expect(server.reports, ['starting a 0', 'stopped a 200', 'starting a 0']);
    expect(taste.verdicts, ['finished a 200']);
  });

  // RD: a song swapped out while paused counts as skipped, so adopting another device's queue (or restoring one) records a skip the user never made.
  test('gives no verdict on a song replaced while paused', () async {
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 30);
    player.show(playing: false);
    player.show(song: b);
    await settled();

    expect(server.reports, ['starting a 0', 'paused a 30']);
  });

  // RD: the player goes idle between a finished song and the next one, so a song that ran to its end is never reported and never counts as finished.
  test(
      'reports a song that ran to its end even with the player idle in between',
      () async {
    player.show(song: a, playing: true, seconds: 0);
    player.show(seconds: 195);
    player.show(playing: false);
    player.show(song: b, playing: true, seconds: 0);
    await settled();

    expect(server.reports,
        ['starting a 0', 'paused a 195', 'stopped a 195', 'starting b 0']);
  });

  // RD: a restored, paused song is announced at launch, or its first play goes out as a resume the server cannot place.
  test('announces a restored song only when it starts playing', () async {
    player.show(song: a, playing: false, seconds: 40);
    await settled();
    expect(server.reports, isEmpty);

    player.show(playing: true);
    player.show(seconds: 50);
    player.show(playing: false);
    player.show(playing: true);
    await settled();

    expect(server.reports, ['starting a 40', 'paused a 50', 'playing a 50']);
  });

  // RD: a local file's id is not a server id, so reporting it makes the server reject the report or count another song.
  test('reports nothing for a local file', () async {
    final local =
        Song(id: '/music/x.mp3', title: 'X', duration: 100, isLocal: true);
    player.show(song: local, playing: true, seconds: 0);
    player.show(song: a, seconds: 0);
    await settled();

    expect(server.reports, ['starting a 0']);
  });

  // RD: a server without playbackReport is sent a request on every pause and song change, each one failing.
  test('reports nothing to a server without playback reports', () async {
    server.extensions = {};
    player.show(song: a, playing: true, seconds: 0);
    player.show(playing: false);
    await settled();

    expect(server.reports, isEmpty);
  });

  /// Leaves [from] for [to] the way the player does: its record of the song left, then the change.
  void leave(Song from, Song to, {required int heard, bool back = false}) {
    player.left =
        (id: from.id, heard: Duration(seconds: heard), unjudged: back);
    player.show(song: to, seconds: 0);
  }

  // RD: going back to the previous song is judged like Next, so a song left within its first seconds to hear
  // the one before again counts as skipped, on the server and here.
  test('gives no verdict on a song left with Back', () async {
    player.show(song: a, playing: true, seconds: 0);
    leave(a, b, heard: 2, back: true);
    await settled();

    expect(server.reports, ['starting a 0', 'starting b 0']);
    expect(taste.verdicts, isEmpty);
  });

  // RD: the verdict uses the position last seen here, which stays where it was when playback started because
  // position changes do not notify, so a song heard for minutes is reported as stopped at its start.
  test('judges by the time the player heard, not a stale position', () async {
    player.show(song: a, playing: true, seconds: 0);
    leave(a, b, heard: 150);
    await settled();

    expect(server.reports, ['starting a 0', 'stopped a 150', 'starting b 0']);
  });

  // RD: the taste model keeps its own rule (or none), so what counts as a skip or a finish here differs from
  // the server's count: skipped songs are recorded as listens, or a song stopped in its outro is not finished.
  test('gives the taste model the server\'s verdict: skip, partial or finished',
      () async {
    final c = Song(id: 'c', title: 'C', duration: 600);
    final d = Song(id: 'd', title: 'D', duration: 40);
    player.show(song: a, playing: true, seconds: 0);
    leave(a, b, heard: 30); // 200 s: before the scrobble point at 100 s
    leave(b, c, heard: 149); // 180 s: past 90 s, short of its last 30 s (150 s)
    leave(c, b, heard: 545); // 600 s: at 90% (540 s), before its last 30 s
    leave(b, d, heard: 150); // 180 s: in its last 30 s, before 90% (162 s)
    leave(d, a,
        heard:
            15); // 40 s: in its last 30 s, but before the scrobble point at 20 s
    await settled();

    expect(taste.verdicts, [
      'skip a 30',
      'partial b 149',
      'finished c 545',
      'finished b 150',
      'skip d 15'
    ]);
  });

  // RD: a song swapped out while paused is recorded here as skipped, though the server is told nothing.
  test('records nothing here for a song replaced while paused', () async {
    player.show(song: a, playing: true, seconds: 0);
    player.show(playing: false);
    leave(a, b, heard: 30);
    await settled();

    expect(taste.verdicts, isEmpty);
  });

  // RD: going back to a song just heard to star it (or hear it again) and moving on counts a skip against it, on
  // the server and here; or the rule swallows a finish too.
  test('a song heard a moment ago gets no skip, but still its finish',
      () async {
    taste.justHeard.add('b');
    player.show(song: a, playing: true, seconds: 0);
    leave(a, b, heard: 150);
    leave(b, a, heard: 3); // 180 s: a skip, but b was just heard
    await settled();

    expect(taste.verdicts, ['partial a 150']);
    expect(server.reports.where((r) => r.startsWith('stopped b')), isEmpty);

    player.show(song: b, playing: true);
    leave(b, a, heard: 170); // finished: counts
    await settled();
    expect(taste.verdicts.last, 'finished b 170');
  });
}
