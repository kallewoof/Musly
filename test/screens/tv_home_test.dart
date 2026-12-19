import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/l10n/app_localizations.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/library_provider.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/screens/tv/tv_home.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:provider/provider.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

/// Records what the TV asks to play.
class _Player extends PlayerProvider {
  _Player()
      : super(SubsonicService(), StorageService(), FakeCastService(),
            UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());

  final played = <String>[];

  @override
  Future<void> smartShuffle({SmartMix? mix, bool wholeLibrary = false}) async =>
      played.add('smart shuffle${wholeLibrary ? ' of the library' : ''}');

  @override
  Future<void> playSong(Song song,
          {List<Song>? playlist,
          int? startIndex,
          Duration? initialPosition,
          bool keepRefill = false,
          Map<String, PickReason>? reasons,
          String? fromPlaylist}) async =>
      played.add('${song.id} of ${playlist?.length} at $startIndex'
          '${fromPlaylist == null ? '' : ' from $fromPlaylist'}');
}

class _Library extends LibraryProvider {
  _Library(this.songs, {this.lists = const []})
      : super(SubsonicService(), MuslyAudioHandler());

  final List<Song> songs;
  final List<Playlist> lists;

  @override
  List<Song> get cachedAllSongs => songs;

  @override
  List<Playlist> get playlists => lists;

  @override
  Future<Playlist> getPlaylist(String playlistId) async =>
      lists.firstWhere((p) => p.id == playlistId);
}

void main() {
  initializeTestEnvironment();

  final songs = [
    Song(id: 'b', title: 'Beta', artist: 'Artist B'),
    Song(id: 'a', title: 'alpha', artist: 'Artist A'),
    Song(id: 'c', title: 'Gamma', artist: 'Artist C'),
  ];

  late _Player player;

  setUp(() => player = _Player());
  tearDown(() => player.dispose());

  Future<void> show(WidgetTester tester, Widget page, LibraryProvider library) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<PlayerProvider>.value(value: player),
        ChangeNotifierProvider<LibraryProvider>.value(value: library),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: page,
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// The remote's centre button.
  Future<void> select(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
  }

  // RD: the songs open somewhere other than Smart Shuffle, or the remote's centre button does not start it, so the
  // one thing the TV is mostly used for takes a scroll and a search.
  testWidgets('Songs opens on Smart Shuffle, which the remote starts',
      (tester) async {
    await show(tester, const TvSongsPage(), _Library(songs));

    await select(tester);

    expect(player.played, ['smart shuffle of the library']);
  });

  // RD: the arrows skip rows or the list's order differs from what is drawn, so the song played is not the one
  // the remote was on.
  testWidgets('down the list, the song the remote is on plays, in title order',
      (tester) async {
    await show(tester, const TvSongsPage(), _Library(songs));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await select(tester);

    expect(player.played, ['b of 3 at 1'],
        reason: 'alpha, Beta, Gamma: the second song is Beta');
  });

  // RD: the TV plays a playlist's songs without the playlist, so an isolated playlist played on the TV counts
  // everywhere.
  testWidgets("a playlist's songs play as the playlist's", (tester) async {
    final playlist = Playlist(id: 'xmas', name: 'Xmas', songs: songs);
    await show(tester, TvPlaylistPage(playlist: playlist),
        _Library(songs, lists: [playlist]));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await select(tester);

    expect(player.played, ['b of 3 at 0 from xmas']);
  });

  // RD: an artist's page matches by name only, so an artist renamed in the tags, or two artists of one name,
  // lose or mix their songs; or a local song without an artist id never shows.
  test("an artist's songs are matched by id, and by name without one", () {
    final artist = Artist(id: 'ar1', name: 'Artist A');
    final library = [
      Song(id: '1', title: 'One', artist: 'Artist A', artistId: 'ar1'),
      Song(id: '2', title: 'Two', artist: 'Artist A', artistId: 'ar2'),
      Song(id: '3', title: 'Three', artist: 'Artist A'),
      Song(id: '4', title: 'Four', artist: 'Other', artistId: 'ar1'),
    ];

    expect(songsBy(artist, library).map((s) => s.id), ['1', '3', '4']);
  });
}
