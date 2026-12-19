import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/models.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/screens/detail/playlist_screen.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';
import 'playlist_delete_test.dart'
    show FakePlaylistSubsonicService, TestPlaylistLibraryProvider;

/// Records the playlist each new queue is played from.
class _Player extends PlayerProvider {
  _Player(FakePlaylistSubsonicService s)
      : super(s, StorageService(), FakeCastService(), UpnpService(),
            MuslyAudioHandler(), JukeboxService(), TranscodingService());

  final from = <String?>[];

  @override
  Future<void> playSong(Song song,
      {List<Song>? playlist,
      int? startIndex,
      Duration? initialPosition,
      bool keepRefill = false,
      Map<String, PickReason>? reasons,
      String? fromPlaylist}) async {
    from.add(fromPlaylist);
  }
}

void main() {
  initializeTestEnvironment();

  // RD: the playlist screen plays its songs without saying which playlist they are from, so an isolated
  // playlist's songs count everywhere, as if it were never isolated.
  testWidgets("the playlist screen plays its songs as the playlist's",
      (tester) async {
    final service = FakePlaylistSubsonicService();
    final player = _Player(service);
    await tester.pumpWidget(createTestApp(
      subsonicService: service,
      playerProvider: player,
      libraryProvider: TestPlaylistLibraryProvider(
          subsonicService: service,
          audioHandler: MuslyAudioHandler(),
          testPlaylists: [
            Playlist(id: 'pl-1', name: 'My Cool Playlist', songs: [
              Song(id: 's1', title: 'Song 1', artist: 'Artist 1'),
            ]),
          ]),
      child: const PlaylistScreen(
          playlistId: 'pl-1', playlistName: 'My Cool Playlist'),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Play'));
    await tester.tap(find.text('Song 1'));
    await tester.pump();

    expect(player.from, ['pl-1', 'pl-1']);
  });
}
