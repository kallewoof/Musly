import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/l10n/app_localizations.dart';
import 'package:musly/models/song.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/like_here.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:musly/widgets/now_playing/like_here_button.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

typedef _Now = ({List<String> active, List<String> liked});

/// A server with the contexts in [active] on and the likes in [liked] per song; [held] keeps a song's answer
/// back until its completer is completed.
class _Server extends SubsonicService {
  List<String> active = const [];
  final liked = <String, Set<String>>{};
  final asked = <String>[];
  final likes = <(String, bool)>[];
  final held = <String, Completer<void>>{};
  bool refuse = false;

  _Now _now(String id) =>
      (active: active, liked: (liked[id] ?? const <String>{}).toList()..sort());

  @override
  Future<_Now?> getContextNow(String id) async {
    asked.add(id);
    await held[id]?.future;
    return _now(id);
  }

  @override
  Future<_Now> likeHere(String id, bool like) async {
    if (refuse) throw Exception('connection refused');
    likes.add((id, like));
    final set = liked.putIfAbsent(id, () => <String>{});
    like ? set.addAll(active) : set.removeAll(active);
    return _now(id);
  }
}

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

  Song? _playing;
  int starRefreshes = 0;

  /// The isolated playlist the queue plays from, if any.
  String? playlist;

  @override
  String? get isolatedPlaylist => playlist;

  set playing(Song? song) {
    _playing = song;
    notifyListeners();
  }

  @override
  Song? get currentSong => _playing;

  @override
  Future<void> refreshCurrentStar() async => starRefreshes++;
}

void main() {
  initializeTestEnvironment();

  final s1 = Song(id: 's1', title: 'Song 1', artist: 'Artist A');
  final s2 = Song(id: 's2', title: 'Song 2', artist: 'Artist A');

  late _Server server;
  late _Player player;
  late LikeHere likeHere;
  var stopped = false;

  // A widget test checks for pending timers before tearDown runs, so it stops the refresh timer itself.
  void stop() {
    likeHere.dispose();
    stopped = true;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = _Server()..active = ['workout'];
    player = _Player();
    likeHere = LikeHere(player, server);
    stopped = false;
  });

  tearDown(() {
    if (!stopped) likeHere.dispose();
    player.dispose();
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  // RD: the likes are not asked again when the song changes, so the button shows the last song's "liked here"
  // and a tap takes back a like this song never had.
  test("shows the new song's likes once the song changes", () async {
    server.liked['s1'] = {'workout'};
    player.playing = s1;
    likeHere.start();
    await settle();
    expect(likeHere.likedHere, isTrue);

    player.playing = s2;
    await settle();

    expect(likeHere.likedHere, isFalse);
    await likeHere.toggle();
    expect(server.likes, [('s2', true)]);
  });

  // RD: the answer for the song just left lands after the new song's and overwrites it.
  test("a late answer for the previous song does not overwrite this one's",
      () async {
    server.liked['s1'] = {'workout'};
    server.held['s1'] = Completer<void>();
    player.playing = s1;
    likeHere.start();
    player.playing = s2;
    await settle();

    server.held['s1']!.complete();
    await settle();

    expect(likeHere.likedHere, isFalse);
  });

  // RD: a second tap likes again rather than taking the like back; or a song liked in one of two contexts on
  // reads as liked, so the tap removes the workout like instead of adding home.
  test('a tap likes in every context on, the next takes it back', () async {
    server.active = ['home', 'workout'];
    server.liked['s1'] = {'workout'};
    player.playing = s1;
    likeHere.start();
    await settle();

    await likeHere.toggle();
    await likeHere.toggle();

    expect(server.likes, [('s1', true), ('s1', false)]);
    expect(server.liked['s1'], isEmpty);
  });

  // RD: the heart is not refreshed after a like here, so it shows the song unstarred though the server starred it.
  test('liking here refreshes the heart', () async {
    player.playing = s1;
    likeHere.start();
    await settle();

    await likeHere.toggle();

    expect(player.starRefreshes, 1);
  });

  // RD: a local file's id, meaningless to the server, is sent to it, and a context on offers the button for it.
  test('a local file is not asked about', () async {
    player.playing = Song(id: 'local:1', title: 'Song 1', isLocal: true);
    likeHere.start();
    await settle();

    expect(server.asked, isEmpty);
    expect(likeHere.active, isEmpty);
  });

  // RD: the contexts are asked only when the song changes, so a workout that starts while a long song plays,
  // or while the app is in the background, never shows the button.
  testWidgets('asks again on return to the app and every few minutes',
      (tester) async {
    server.active = const [];
    player.playing = s1;
    likeHere.start();
    await tester.pump();
    expect(likeHere.active, isEmpty);

    server.active = ['workout'];
    likeHere.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(likeHere.active, ['workout']);

    server.active = const [];
    await tester.pump(LikeHere.refreshEvery);
    expect(likeHere.active, isEmpty);
    stop();
  });

  group('button', () {
    Widget app() => ChangeNotifierProvider<LikeHere>.value(
          value: likeHere,
          child: const MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: Center(child: LikeHereButton())),
          ),
        );

    // RD: the button shows while no context is on, where a tap would like the song nowhere; or it never shows.
    testWidgets('is offered only while a context is on', (tester) async {
      server.active = const [];
      player.playing = s1;
      likeHere.start();
      await tester.pumpWidget(app());
      await tester.pump();
      expect(find.byKey(const ValueKey('like-here')), findsNothing);

      server.active = ['workout'];
      await likeHere.refresh();
      await tester.pump();
      expect(find.byKey(const ValueKey('like-here')), findsOneWidget);
      stop();
    });

    // RD: the button shows for a queue from an isolated playlist, so a carol liked during a workout is liked for
    // the gym, outside the playlist it was meant to stay in.
    testWidgets('is not offered while the queue plays from an isolated playlist',
        (tester) async {
      server.active = ['workout'];
      player.playing = s1;
      player.playlist = 'xmas';
      likeHere.start();
      await tester.pumpWidget(ChangeNotifierProvider<PlayerProvider>.value(
          value: player, child: app()));
      await tester.pump();
      expect(find.byKey(const ValueKey('like-here')), findsNothing);

      player.playlist = null;
      player.playing = s1;
      await tester.pump();
      expect(find.byKey(const ValueKey('like-here')), findsOneWidget);
      stop();
    });

    // RD: a like the server refused is swallowed, so the user believes the song is liked here.
    testWidgets('says so when the like is not saved', (tester) async {
      player.playing = s1;
      likeHere.start();
      await tester.pumpWidget(app());
      await tester.pump();
      server.refuse = true;

      await tester.tap(find.byKey(const ValueKey('like-here')));
      await tester.pump();

      expect(find.byType(SnackBar), findsOneWidget);
      stop();
    });
  });
}
