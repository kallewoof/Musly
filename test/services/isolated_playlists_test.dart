import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/models.dart';
import 'package:musly/services/isolated_playlists.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../fake_queue_server.dart';

void main() {
  initializeTestEnvironment();

  late FakeQueueServer server;
  late SubsonicService service;

  setUp(() async {
    server = FakeQueueServer()
      ..playlists = {
        'xmas': (songs: ['x0', 'x1'], isolated: true),
        'mix': (songs: ['s0'], isolated: false),
      };
    await server.start();
    SharedPreferences.setMockInitialValues({});
    await StorageService().init();
    service = SubsonicService();
    await service.configure(ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p'));
  });

  tearDown(() async => server.stop());

  // RD: every playlist's songs are taken for isolated, or the flag is read under another name, so the whole
  // library's playlists vanish from Smart Shuffle, or no season's songs do.
  test("knows the isolated playlists' songs, and only theirs", () async {
    final isolated = IsolatedPlaylists(service);
    await isolated.refresh();

    expect(isolated.isIsolated('xmas'), isTrue);
    expect(isolated.isIsolated('mix'), isFalse);
    expect(isolated.holdsSong('x1'), isTrue);
    expect(isolated.holdsSong('s0'), isFalse);
  });

  // RD: the list is only fetched, never kept, so a phone without signal plays the carols in Smart Shuffle and
  // counts the season's plays everywhere.
  test('keeps the list for when the server cannot be reached', () async {
    await IsolatedPlaylists(service).refresh();
    await server.stop();

    final offline = IsolatedPlaylists(service);
    await offline.refresh();

    expect(offline.holdsSong('x0'), isTrue);
  });

  // RD: a like the server refused stays shown, so the heart says liked while the playlist's Smart Shuffle never
  // hears of it; or the failure is swallowed and nobody is told.
  test('puts a refused like back, and says so', () async {
    final isolated = IsolatedPlaylists(service);
    await isolated.refresh();
    server.refuse.add('unimouseLikeInPlaylist');

    await expectLater(isolated.like('xmas', 'x0', true), throwsA(anything));

    expect(isolated.isLiked('xmas', 'x0'), isFalse);
  });

  // RD: isolating waits for the next hourly refresh, so the plays right after the switch still count
  // everywhere.
  test('takes an isolation at once', () async {
    final isolated = IsolatedPlaylists(service);
    await isolated.refresh();

    await isolated.setIsolated(Playlist(id: 'mix', name: 'mix'), true);

    expect(isolated.isIsolated('mix'), isTrue);
    expect(server.lastParams['unimouseSetPlaylistIsolated']!['isolated'],
        ['true']);
  });
}
