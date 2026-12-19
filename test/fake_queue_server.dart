import 'dart:convert';
import 'dart:io';

/// A Subsonic server holding one play queue, speaking the two index-based endpoints over real HTTP.
class FakeQueueServer {
  late HttpServer _server;
  final saves = <Map<String, List<String>>>[];

  /// Each scrobble request's parameters, in order.
  final scrobbles = <Map<String, List<String>>>[];
  bool failSaves = false;

  /// Off for a server without the OpenSubsonic index-based queue (gonic, older Navidrome).
  bool indexBasedQueue = true;

  /// On for our navidrome build, which keeps users' tag edits.
  bool tagOverlay = false;

  /// On for our navidrome build, which keeps the saving client's state with the queue.
  bool queueState = false;

  /// What getRecentlyHeard answers (our navidrome build): songs heard on any device, newest first. Null for a
  /// server without the extension.
  List<({String id, DateTime at})>? recentlyHeard;

  /// What unimouseGetSongScores answers (our navidrome build), by song id: extremeMetal, burst, happy, valence.
  /// Null for a server without the extension.
  Map<String, Map<String, double>>? songScores;

  /// The user's playlists (our navidrome build, which isolates playlists), by id: their songs, and whether
  /// isolated. Null for a server without the extension.
  Map<String, ({List<String> songs, bool isolated})>? playlists;

  /// What unimouseGetPlaylistListening answers, by playlist id.
  final listening = <String, List<Map<String, dynamic>>>{};

  /// Refuses the next requests to these endpoints ("unimouseLikeInPlaylist").
  final refuse = <String>{};

  /// The version every answer reports, as navidrome's do; none when null.
  String? serverVersion;

  /// Delays the answer to a ping, to let a test act while a device waits for the server.
  Duration pingDelay = Duration.zero;

  /// Delays the queue lookup, to let a test act while a device waits for the server.
  Duration getDelay = Duration.zero;

  /// How long each coming save takes before it is stored, first save first; later saves take none.
  final saveDelays = <Duration>[];
  int gets = 0;
  Map<String, dynamic>? queue;
  var _clock = 0;

  /// The parameters of the last request to each endpoint, by endpoint name ("setTagOverlay").
  final lastParams = <String, Map<String, List<String>>>{};

  /// What getSong answers with, when set.
  Map<String, dynamic>? song;

  /// The song ids getSimilarSongs2 and getRandomSongs answer with.
  List<String> similarIds = const [];
  List<String> randomIds = const [];

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  /// What another device's save leaves on the server.
  void saveFromOtherDevice(
      String client, List<String> ids, int index, int positionMs,
      {String? state}) {
    queue = {
      if (state != null) 'unimouseState': state,
      'entry': [
        for (final id in ids) {'id': id, 'title': 'T-$id', 'duration': 200}
      ],
      'currentIndex': index,
      'position': positionMs,
      'changed': DateTime.now()
          .toUtc()
          .add(Duration(microseconds: ++_clock))
          .toIso8601String(),
      'changedBy': client,
    };
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    final params = <String, List<String>>{};
    void add(String query) {
      for (final pair in query.split('&').where((p) => p.isNotEmpty)) {
        final i = pair.indexOf('=');
        final key = Uri.decodeQueryComponent(pair.substring(0, i));
        params
            .putIfAbsent(key, () => [])
            .add(Uri.decodeQueryComponent(pair.substring(i + 1)));
      }
    }

    add(req.uri.query);
    add(body);
    lastParams[req.uri.pathSegments.last] = params;
    if (req.uri.path.endsWith('/scrobble')) scrobbles.add(params);
    Map<String, dynamic> response = {'status': 'ok'};
    final endpoint = req.uri.pathSegments.last;
    if (refuse.contains(endpoint)) {
      response = {
        'status': 'failed',
        'error': {'code': 50, 'message': 'refused'}
      };
    } else if (endpoint == 'getPlaylists' && playlists != null) {
      response['playlists'] = {
        'playlist': [
          for (final e in playlists!.entries)
            {
              'id': e.key,
              'name': e.key,
              if (e.value.isolated) 'unimouseIsolated': true
            }
        ]
      };
    } else if (endpoint == 'getPlaylist' && playlists != null) {
      final id = params['id']!.single;
      final p = playlists![id]!;
      response['playlist'] = {
        'id': id,
        'name': id,
        if (p.isolated) 'unimouseIsolated': true,
        'entry': [
          for (final s in p.songs) {'id': s, 'title': 'T-$s', 'duration': 200}
        ]
      };
    } else if (endpoint == 'unimouseSetPlaylistIsolated') {
      final id = params['id']!.single;
      playlists![id] = (
        songs: playlists![id]!.songs,
        isolated: params['isolated']!.single == 'true'
      );
    } else if (endpoint == 'unimouseGetPlaylistListening') {
      response['playlistListening'] = {
        'song': listening[params['id']!.single] ?? const []
      };
    } else if (req.uri.path.endsWith('/savePlayQueueByIndex')) {
      if (failSaves) {
        response = {
          'status': 'failed',
          'error': {'code': 0, 'message': 'down'}
        };
      } else {
        if (saveDelays.isNotEmpty)
          await Future<void>.delayed(saveDelays.removeAt(0));
        saves.add(params);
        final ids = params['id'] ?? [];
        saveFromOtherDevice(
            params['c']!.single,
            ids,
            int.parse(params['currentIndex']!.single),
            int.parse(params['position']!.single),
            state: params['unimouseState']?.single);
      }
    } else if (req.uri.path.endsWith('/getOpenSubsonicExtensions')) {
      response['openSubsonicExtensions'] = [
        if (indexBasedQueue)
          {
            'name': 'indexBasedQueue',
            'versions': [1]
          },
        if (tagOverlay)
          {
            'name': 'unimouseTagOverlay',
            'versions': [1]
          },
        if (queueState)
          {
            'name': 'unimouseQueueState',
            'versions': [1]
          },
        if (recentlyHeard != null)
          {
            'name': 'unimouseRecentlyHeard',
            'versions': [1]
          },
        if (songScores != null)
          {
            'name': 'unimouseSongScores',
            'versions': [1]
          },
        if (playlists != null)
          {
            'name': 'unimouseIsolatedPlaylists',
            'versions': [1]
          },
      ];
    } else if (req.uri.path.endsWith('/unimouseGetSongScores')) {
      response['songScores'] = {
        'score': [
          for (final e in songScores!.entries) {'id': e.key, ...e.value}
        ]
      };
    } else if (req.uri.path.endsWith('/setTagOverlay')) {
      response['tagOverlay'] = {'id': params['id']!.single};
    } else if (req.uri.path.endsWith('/getSong') && song != null) {
      response['song'] = song;
    } else if (req.uri.path.endsWith('/getSimilarSongs2')) {
      response['similarSongs2'] = {
        'song': [
          for (final id in similarIds) {'id': id, 'title': 'T-$id'}
        ]
      };
    } else if (req.uri.path.endsWith('/getRandomSongs')) {
      response['randomSongs'] = {
        'song': [
          for (final id in randomIds) {'id': id, 'title': 'T-$id'}
        ]
      };
    } else if (req.uri.path.endsWith('/getRecentlyHeard')) {
      final since = DateTime.fromMillisecondsSinceEpoch(
          int.parse(params['since']!.single));
      response['recentlyHeard'] = {
        'song': [
          for (final h in recentlyHeard ?? const <({String id, DateTime at})>[])
            if (!h.at.isBefore(since))
              {'id': h.id, 'heard': h.at.toUtc().toIso8601String()}
        ]
      };
    } else if (req.uri.path.endsWith('/getPlayQueueByIndex')) {
      gets++;
      await Future<void>.delayed(getDelay);
      response['playQueueByIndex'] = queue ?? {'username': 'u'};
    } else if (req.uri.path.endsWith('/ping')) {
      await Future<void>.delayed(pingDelay);
    }
    if (serverVersion != null) {
      response
        ..['type'] = 'navidrome'
        ..['serverVersion'] = serverVersion;
    }
    req.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({'subsonic-response': response}));
    await req.response.close();
  }
}
