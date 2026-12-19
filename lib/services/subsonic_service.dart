import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/song_score.dart';
import '../models/models.dart';
import 'auth_log.dart';
import 'client_identity.dart';
import 'jellyfin_service.dart';
import 'youtube_service.dart';
import 'storage_service.dart';
import 'lrclib_service.dart';
import 'library_database_service.dart';
import 'update_service.dart';
import 'ytdlp_service.dart';

class PingResult {
  final bool success;
  final String? error;
  final String? serverType;
  final String? serverVersion;

  PingResult({
    required this.success,
    this.error,
    this.serverType,
    this.serverVersion,
  });
}

/// The request never reached the server (refused, unresolvable, or no connection within the timeout), so
/// it cannot have been applied. Prints like the plain [Exception] it replaces.
class ServerUnreachableException implements Exception {
  const ServerUnreachableException(this.message);
  final String message;

  @override
  String toString() => 'Exception: $message';
}

class SubsonicService {
  Dio _dio;
  ServerConfig? _config;
  JellyfinService? _jellyfin;
  YoutubeService? _youtube;

  static const String _apiVersion = '1.16.1';

  ClientIdentity _identity = ClientIdentity.anonymous;
  ClientIdentity get identity => _identity;

  SubsonicService() : _dio = Dio() {
    _dio = _newDio();
  }

  Dio _newDio() {
    final dio = Dio();
    dio.options.connectTimeout = const Duration(seconds: 30);
    dio.options.receiveTimeout = const Duration(seconds: 30);
    dio.options.headers['User-Agent'] = _identity.userAgent;
    _addLogInterceptor(dio);
    return dio;
  }

  static String _sanitizeUrl(String url) {
    try {
      final uri = Uri.parse(url);
      final q = Map<String, String>.from(uri.queryParameters);
      for (final key in const [
        'p',
        't',
        's',
        'password',
        'api_key',
        'token',
        'apiToken',
        'apiKey',
        'auth'
      ]) {
        if (q.containsKey(key)) q[key] = '***';
      }
      return uri.replace(queryParameters: q).toString();
    } catch (_) {
      return url;
    }
  }

  void _addLogInterceptor(Dio dio) {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.extra['_logSw'] = Stopwatch()..start();
          final safe = _sanitizeUrl(options.uri.toString());
          debugPrint('[Musly] → ${options.method} $safe');
          handler.next(options);
        },
        onResponse: (response, handler) {
          final sw = response.requestOptions.extra['_logSw'] as Stopwatch?;
          sw?.stop();
          final ms = sw?.elapsedMilliseconds ?? 0;
          final safe = _sanitizeUrl(response.requestOptions.uri.toString());
          debugPrint('[Musly] ← ${response.statusCode} $safe (${ms}ms)');
          handler.next(response);
        },
        onError: (e, handler) {
          final sw = e.requestOptions.extra['_logSw'] as Stopwatch?;
          sw?.stop();
          final ms = sw?.elapsedMilliseconds ?? 0;
          final safe = _sanitizeUrl(e.requestOptions.uri.toString());
          debugPrint('[Musly] ✗ ${e.type.name} $safe (${ms}ms) — ${e.message}');
          if (e.error != null) debugPrint('[Musly]   cause: ${e.error}');
          handler.next(e);
        },
      ),
    );
  }

  String? _activeBaseUrl;
  String get activeBaseUrl => _activeBaseUrl ?? _config?.normalizedUrl ?? '';

  /// The address requests currently go to. Changes when the LAN address starts or stops answering.
  final ValueNotifier<String?> route = ValueNotifier<String?>(null);

  void _setRoute(String baseUrl) {
    _activeBaseUrl = baseUrl;
    route.value = baseUrl;
  }

  bool get _onLan {
    final lan = _config?.normalizedLanUrl;
    return lan != null && activeBaseUrl == lan;
  }

  /// Whether requests currently go to an address on the local network: the LAN address in use, or a server
  /// whose only address is local (a desktop that never leaves home).
  bool get routeIsLocal => isLocalAddress(activeBaseUrl);

  /// `.local` and dotless names, localhost, and the private and link-local IPv4 and IPv6 ranges.
  static bool isLocalAddress(String baseUrl) {
    final host = Uri.tryParse(baseUrl)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return false;
    if (host == 'localhost' || host.endsWith('.local')) return true;
    final ip = InternetAddress.tryParse(host);
    if (ip == null) return !host.contains('.');
    if (ip.isLoopback || ip.isLinkLocal) return true;
    if (ip.type == InternetAddressType.IPv4) {
      final b = ip.rawAddress;
      return b[0] == 10 ||
          (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
          (b[0] == 192 && b[1] == 168);
    }
    return (ip.rawAddress[0] & 0xfe) == 0xfc;
  }

  /// Routes requests to the LAN address while it answers as a Subsonic server, otherwise to the public
  /// one. Called at configure time and again whenever the network may have changed.
  Future<void> refreshRoute() async {
    final config = _config;
    if (config == null ||
        config.isJellyfin ||
        config.serverFamily == 'youtube') {
      return;
    }
    final check = ++_routeCheck;
    final lan = config.normalizedLanUrl;
    final asked = Stopwatch()..start();
    final next = lan != null && await _answersAsSubsonic(lan)
        ? lan
        : config.normalizedUrl;
    unawaited(AuthLog.instance.record(lan == null
        ? 'address: public (no home address set)'
        : 'address: ${next == lan ? 'home' : 'public'} '
            '(home address checked in ${asked.elapsedMilliseconds} ms)'));
    // A newer check, or another server configured meanwhile, owns the route now.
    if (check != _routeCheck || !identical(config, _config)) return;
    if (next != _activeBaseUrl) debugPrint('[Subsonic] Route: $next');
    _setRoute(next);
  }

  int _routeCheck = 0;

  /// A 200 alone is not enough: a captive portal on a private address answers every request with one.
  Future<bool> _answersAsSubsonic(String baseUrl) async {
    try {
      final q = _getAuthParams()
          .entries
          .map((e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
          .join('&');
      final resp = await _dio
          .get('$baseUrl/rest/ping?$q')
          .timeout(const Duration(seconds: 3));
      final data =
          resp.data is String ? json.decode(resp.data as String) : resp.data;
      return data is Map && data['subsonic-response']?['status'] == 'ok';
    } catch (_) {
      return false;
    }
  }

  Future<void> configure(ServerConfig config) async {
    _config = config;
    _extensions = null;
    _identity = ClientIdentity.forInstall(
      installId: await StorageService().getOrCreateInstallId(),
      version: UpdateService.currentVersion,
    );
    _setRoute(config.normalizedUrl);
    if (config.isJellyfin) {
      _jellyfin ??= JellyfinService();
      _jellyfin!.configure(config);
      _youtube?.dispose();
      _youtube = null;
    } else if (config.serverFamily == 'youtube') {
      _youtube ??= YoutubeService();
      _jellyfin = null;
    } else {
      _jellyfin = null;
      _youtube?.dispose();
      _youtube = null;
      await _configureCertificateValidation(
        config.allowSelfSignedCertificates,
        customCertPath: config.customCertificatePath,
        clientCertPath: config.clientCertificatePath,
        clientCertPassword: config.clientCertificatePassword,
      );

      await refreshRoute();
    }

    _clientSalt = await StorageService().getOrCreateSubsonicSalt();
    _stableAuthParams = null;
  }

  bool get isYoutube => _youtube != null;

  bool get isJellyfin => _jellyfin != null;

  Future<AudioSource?> getYoutubeAudioSource(Song song) async {
    if (_youtube != null) return _youtube!.buildAudioSource(song.id);
    return null;
  }

  Future<String> resolveStreamUrlAsync(Song song) async {
    if (_youtube != null) {
      return _youtube!.resolveStreamUrl(song.id);
    }
    return getStreamUrl(song.id);
  }

  Future<void> _configureCertificateValidation(
    bool allowSelfSigned, {
    String? customCertPath,
    String? clientCertPath,
    String? clientCertPassword,
  }) async {
    _dio = _newDio();

    final hasCustomServerCert =
        customCertPath != null && customCertPath.isNotEmpty;
    final hasClientCert = clientCertPath != null && clientCertPath.isNotEmpty;

    if (hasCustomServerCert || allowSelfSigned || hasClientCert) {
      Uint8List? customServerCertBytes;
      Uint8List? clientCertBytes;

      if (hasCustomServerCert) {
        try {
          final file = File(customCertPath);
          if (await file.exists()) {
            customServerCertBytes = await file.readAsBytes();
          }
        } catch (e) {
          debugPrint('Failed to load custom server certificate: $e');
        }
      }

      if (hasClientCert) {
        try {
          final file = File(clientCertPath);
          if (await file.exists()) {
            clientCertBytes = await file.readAsBytes();
          }
        } catch (e) {
          debugPrint('Failed to load client certificate: $e');
        }
      }

      String? targetHost;
      try {
        if (_config != null && _config!.serverUrl.isNotEmpty) {
          targetHost = Uri.tryParse(_config!.normalizedUrl)?.host;
        }
      } catch (_) {}

      HttpClient createClient() {
        HttpClient buildClient(SecurityContext? context) {
          return HttpOverrides.runWithHttpOverrides(() {
            final client =
                (context != null) ? HttpClient(context: context) : HttpClient();
            client.connectionTimeout = const Duration(seconds: 15);
            client.idleTimeout = const Duration(seconds: 15);
            if (allowSelfSigned) {
              client.badCertificateCallback = (cert, host, port) {
                if (targetHost != null &&
                    targetHost.isNotEmpty &&
                    host.toLowerCase() == targetHost.toLowerCase()) {
                  return true;
                }
                return false;
              };
            }
            return client;
          }, _RealHttpOverrides());
        }

        try {
          SecurityContext? context;
          try {
            context = SecurityContext(withTrustedRoots: true);
          } catch (_) {
            try {
              context = SecurityContext.defaultContext;
            } catch (_) {
              context = null;
            }
          }

          if (context != null) {
            if (hasCustomServerCert && customServerCertBytes != null) {
              try {
                context.setTrustedCertificatesBytes(customServerCertBytes);
              } catch (e) {
                debugPrint('Failed to set trusted server certificates: $e');
              }
            }

            if (hasClientCert && clientCertBytes != null) {
              final password =
                  (clientCertPassword != null && clientCertPassword.isNotEmpty)
                      ? clientCertPassword
                      : null;
              try {
                context.useCertificateChainBytes(clientCertBytes,
                    password: password);
              } catch (e) {
                debugPrint('Failed to use client certificate chain: $e');
              }
              try {
                context.usePrivateKeyBytes(clientCertBytes, password: password);
              } catch (e) {
                debugPrint('Failed to use client private key: $e');
              }
            }
          }

          return buildClient(context);
        } catch (e) {
          debugPrint('Failed to configure TLS: $e');
          return buildClient(null);
        }
      }

      HttpOverrides.global = _TlsHttpOverrides(createClient);

      (_dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient =
          createClient;
    } else {
      HttpOverrides.global = null;
    }
  }

  ServerConfig? get config => _config;

  bool get isConfigured => _config != null && _config!.isValid;

  Map<String, String> _getAuthParams() {
    if (_config == null) throw Exception('Server not configured');

    final params = <String, String>{
      'u': _config!.username,
      'v': _apiVersion,
      'c': _identity.clientName,
      'f': 'json',
    };

    if (_config!.useLegacyAuth) {
      params['p'] = _config!.password;
    } else {
      final salt = const Uuid().v4().substring(0, 8);
      final token =
          md5.convert(utf8.encode('${_config!.password}$salt')).toString();
      params['t'] = token;
      params['s'] = salt;
    }

    return params;
  }

  Map<String, String>? _stableAuthParams;
  String? _clientSalt;

  void _ensureStableAuthParams() {
    if (_stableAuthParams != null) return;
    if (_config == null) return;

    final params = <String, String>{
      'u': _config!.username,
      'v': _apiVersion,
      'c': _identity.clientName,
      'f': 'json',
    };

    if (_config!.useLegacyAuth) {
      params['p'] = _config!.password;
    } else {
      final salt = _clientSalt ?? 'fallback_salt';
      final token =
          md5.convert(utf8.encode('${_config!.password}$salt')).toString();
      params['t'] = token;
      params['s'] = salt;
    }
    _stableAuthParams = params;
  }

  String _buildUrl(String endpoint, [Map<String, String>? extraParams]) {
    if (_config == null) throw Exception('Server not configured');

    final params = _getAuthParams();
    if (extraParams != null) {
      params.addAll(extraParams);
    }

    if (_config!.selectedMusicFolderIds.isNotEmpty) {
      params['musicFolderId'] = _config!.selectedMusicFolderIds.first;
    }

    final queryString = params.entries
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');

    return '$activeBaseUrl/rest/$endpoint?$queryString';
  }

  Future<Map<String, dynamic>> _request(
    String endpoint, [
    Map<String, String>? params,
  ]) async {
    final url = _buildUrl(endpoint, params);

    try {
      Response response;
      try {
        response = await _dio.get(url);
      } on DioException catch (e) {
        if (!_onLan || !_isUnreachable(e)) rethrow;
        debugPrint(
            '[Subsonic] LAN unreachable, falling back to the public URL');
        _setRoute(_config!.normalizedUrl);
        response = await _dio.get(_buildUrl(endpoint, params));
      }
      final data = response.data;

      if (data is String) {
        return json.decode(data);
      }

      final subsonicResponse = data['subsonic-response'];
      if (subsonicResponse == null) {
        throw Exception('Invalid response format');
      }

      if (subsonicResponse['status'] != 'ok') {
        final error = subsonicResponse['error'];
        throw Exception(error?['message'] ?? 'Unknown error');
      }

      return subsonicResponse;
    } on DioException catch (e) {
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
          throw const ServerUnreachableException(
              'Connection timed out. Check your server URL.');
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          throw Exception('Connection timed out. Check your server URL.');
        case DioExceptionType.connectionError:
          final cause = e.error?.toString() ?? '';
          if (cause.contains('HandshakeException') ||
              cause.contains('CERTIFICATE_VERIFY_FAILED') ||
              cause.contains('SSL')) {
            throw Exception(
                'SSL certificate error. Enable "Allow Self-Signed Certificates" for custom CA servers.');
          }
          throw const ServerUnreachableException(
              'Cannot connect to server. Check the URL and your internet connection.');
        case DioExceptionType.badResponse:
          final status = e.response?.statusCode;
          if (status == 401 || status == 403) {
            throw Exception('Invalid username or password.');
          }
          if (status == 404) {
            throw Exception('Server not found. Check your URL path.');
          }
          if (status == 502 || status == 503 || status == 504) {
            // A proxy (Cloudflare, nginx) answering for a server it cannot reach.
            throw ServerUnreachableException(
                'Server unavailable ($status). Try again shortly.');
          }
          if (status != null && status >= 500) {
            throw Exception(
                'Server error ($status). The server failed to process the request.');
          }
          throw Exception('Request failed (HTTP $status).');
        default:
          throw Exception('Network error. Check your connection.');
      }
    }
  }

  /// Saves the queue as the user's server-side play queue, by index so a song queued twice stays twice.
  /// Sent as a form POST: a long queue's ids would overflow a GET URL. [state] is how this device plays the
  /// queue, for a server with the `unimouseQueueState` extension.
  Future<void> savePlayQueue(
      List<String> songIds, int currentIndex, Duration position,
      {Map<String, Object?>? state}) async {
    if (_config == null) throw Exception('Server not configured');
    final response = await _dio.post(
      '$activeBaseUrl/rest/savePlayQueueByIndex',
      data: {
        ..._getAuthParams(),
        'id': songIds,
        'currentIndex': '$currentIndex',
        'position': '${position.inMilliseconds}',
        if (state != null) 'unimouseState': jsonEncode(state),
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        listFormat: ListFormat.multi,
      ),
    );
    final body = response.data is String
        ? json.decode(response.data as String)
        : response.data;
    final status = body?['subsonic-response']?['status'];
    if (status != 'ok') {
      throw Exception(body?['subsonic-response']?['error']?['message'] ??
          'savePlayQueue failed');
    }
  }

  Future<Set<String>>? _extensions;

  /// The server's OpenSubsonic extensions, fetched once per configured server. Empty for a server that
  /// does not implement OpenSubsonic, or when the lookup fails (it is retried on the next call).
  Future<Set<String>> openSubsonicExtensions() {
    return _extensions ??= () async {
      try {
        final response = await _request('getOpenSubsonicExtensions');
        final list = response['openSubsonicExtensions'] as List<dynamic>? ?? [];
        return {for (final e in list) (e as Map)['name'] as String};
      } catch (e) {
        _extensions = null;
        debugPrint('[Subsonic] getOpenSubsonicExtensions failed: $e');
        return <String>{};
      }
    }();
  }

  /// Whether the server keeps users' tag edits (navidrome's `unimouseTagOverlay`, in our build). Subsonic only.
  Future<bool> supportsTagOverlay() async =>
      _jellyfin == null &&
      _youtube == null &&
      (await openSubsonicExtensions()).contains('unimouseTagOverlay');

  Future<TagOverlay> getTagOverlay(String id) async => TagOverlay.fromJson(
      (await _request('getTagOverlay', {'id': id}))['tagOverlay']
          as Map<String, dynamic>);

  /// Edits the song's tags on the server: each field given replaces that tag (an empty one clears it), and the
  /// server re-reads the song with the edit in the background.
  Future<TagOverlay> setTagOverlay(
    String id, {
    String? title,
    String? artist,
    String? composer,
    String? album,
  }) async {
    final response = await _request('setTagOverlay', {
      'id': id,
      if (title != null) 'title': title,
      if (artist != null) 'artist': artist,
      if (composer != null) 'composer': composer,
      if (album != null) 'album': album,
    });
    return TagOverlay.fromJson(response['tagOverlay'] as Map<String, dynamic>);
  }

  Future<void> resetTagOverlay(String id) =>
      _request('resetTagOverlay', {'id': id});

  /// The song as the server has it now, with its composers (OpenSubsonic contributors), which [Song] does not
  /// carry. Subsonic only.
  Future<({Song song, List<String> composers})> getSongWithComposers(
      String id) async {
    final json =
        (await _request('getSong', {'id': id}))['song'] as Map<String, dynamic>;
    final composers = [
      for (final c in (json['contributors'] as List<dynamic>? ?? const []))
        if ((c as Map)['role'] == 'composer')
          (c['artist'] as Map)['name'] as String
    ];
    return (song: Song.fromJson(json), composers: composers);
  }

  /// The songs the user played or skipped since [since], on any device, newest first. Empty from a server
  /// without the `unimouseRecentlyHeard` extension.
  Future<List<({String id, DateTime at})>> getRecentlyHeard(
      DateTime since) async {
    if (!(await openSubsonicExtensions()).contains('unimouseRecentlyHeard')) {
      return const [];
    }
    final response = await _request(
        'getRecentlyHeard', {'since': '${since.millisecondsSinceEpoch}'});
    final songs = response['recentlyHeard']?['song'] as List<dynamic>? ?? [];
    return [
      for (final s in songs.cast<Map<String, dynamic>>())
        (id: s['id'] as String, at: DateTime.parse(s['heard'] as String)),
    ];
  }

  /// The user's contexts that are on now (a workout, home) and those song [id] is liked in. Null from a server
  /// without the `unimouseContextLikes` extension.
  Future<({List<String> active, List<String> liked})?> getContextNow(
      String id) async {
    if (!(await openSubsonicExtensions()).contains('unimouseContextLikes')) {
      return null;
    }
    return _contextNow(await _request('unimouseGetContext', {'id': id}));
  }

  /// Likes song [id] in the contexts on now, which also stars it, or takes those likes back ([liked] false),
  /// which leaves the star.
  Future<({List<String> active, List<String> liked})> likeHere(
          String id, bool liked) async =>
      _contextNow(await _request(
          'unimouseLikeHere', {'id': id, 'liked': liked ? 'true' : 'false'}));

  static ({List<String> active, List<String> liked}) _contextNow(
      Map<String, dynamic> response) {
    final now = response['contextNow'] as Map<String, dynamic>? ?? const {};
    List<String> names(Object? v) =>
        [for (final n in (v as List<dynamic>? ?? const [])) n.toString()];
    return (active: names(now['active']), liked: names(now['liked']));
  }

  /// How the server's songs sound, by song id; null from a server without the unimouseSongScores extension.
  Future<Map<String, SongScore>?> getSongScores() async {
    if (!(await openSubsonicExtensions()).contains('unimouseSongScores')) {
      return null;
    }
    final response = await _request('unimouseGetSongScores');
    final list = (response['songScores'] as Map<String, dynamic>?)?['score']
            as List<dynamic>? ??
        const [];
    return {
      for (final e in list.cast<Map<String, dynamic>>())
        e['id'] as String: SongScore.fromJson(e)
    };
  }

  /// Whether the server keeps isolated playlists, whose listens and likes count only within them.
  Future<bool> hasIsolatedPlaylists() async =>
      !isJellyfin &&
      !isYoutube &&
      (await openSubsonicExtensions()).contains('unimouseIsolatedPlaylists');

  /// Isolates playlist [id] ([isolated] true), or ends its isolation.
  Future<void> setPlaylistIsolated(String id, bool isolated) async {
    await _request('unimouseSetPlaylistIsolated',
        {'id': id, 'isolated': isolated ? 'true' : 'false'});
  }

  /// The user's record within isolated playlist [id]: each song heard from it or liked in it.
  Future<List<PlaylistListening>> getPlaylistListening(String id) async {
    final response = await _request('unimouseGetPlaylistListening', {'id': id});
    final list = (response['playlistListening']
            as Map<String, dynamic>?)?['song'] as List<dynamic>? ??
        const [];
    return [
      for (final e in list.cast<Map<String, dynamic>>())
        PlaylistListening.fromJson(e)
    ];
  }

  /// Likes song [id] within isolated playlist [playlistId], without starring it, or takes the like back.
  Future<void> likeInPlaylist(String id, String playlistId, bool liked) async {
    await _request('unimouseLikeInPlaylist',
        {'id': id, 'playlistId': playlistId, 'liked': liked ? 'true' : 'false'});
  }

  Future<RemotePlayQueue?> getPlayQueue() async {
    final response = await _request('getPlayQueueByIndex');
    final queue = response['playQueueByIndex'];
    if (queue is! Map<String, dynamic>) return null;
    return RemotePlayQueue.fromJson(queue);
  }

  static bool _isUnreachable(DioException e) =>
      e.type == DioExceptionType.connectionError ||
      e.type == DioExceptionType.connectionTimeout;

  Future<bool> ping() async {
    try {
      await _request('ping');
      return true;
    } catch (e) {
      return false;
    }
  }

  Future<PingResult> pingWithError() async {
    if (_jellyfin != null) return _jellyfin!.pingWithError();
    if (_youtube != null) return _youtube!.pingWithError();
    try {
      final response = await _request('ping');
      String? type = response['type'] as String?;
      final serverVersion = response['serverVersion'] as String?;
      final isOpenSubsonic = response['openSubsonic'] == true ||
          response['openSubsonic'] == 'true';

      if (type != null) {
        final lower = type.toLowerCase();
        if (lower.contains('octofiesta') ||
            lower.contains('octo-fiesta') ||
            lower.contains('fiesta')) {
          type = 'Octo-Fiesta';
        }
      } else if (isOpenSubsonic) {
        type = 'OpenSubsonic';
      }

      return PingResult(
        success: true,
        serverType: type,
        serverVersion: serverVersion,
      );
    } catch (e) {
      return PingResult(success: false, error: e.toString());
    }
  }

  Future<List<MusicFolder>> getMusicFolders() async {
    if (_jellyfin != null) {
      final libs = await _jellyfin!.getMusicLibraries();
      return libs
          .map(
            (l) => MusicFolder(
              id: l['Id']?.toString() ?? '',
              name: l['Name']?.toString() ?? 'Music',
            ),
          )
          .toList();
    }
    try {
      final response = await _request('getMusicFolders');
      final folders = <MusicFolder>[];

      final foldersData = response['musicFolders']?['musicFolder'];
      if (foldersData is List) {
        folders.addAll(
          foldersData.map(
            (f) => MusicFolder.fromJson(f as Map<String, dynamic>),
          ),
        );
      }

      return folders;
    } catch (e) {
      return [];
    }
  }

  String getCoverArtUrl(String? coverArt, {int size = 600}) {
    if (_jellyfin != null) {
      return _jellyfin!.getCoverArtUrl(coverArt, size: size);
    }
    if (_youtube != null) return _youtube!.getCoverArtUrl(coverArt, size: size);
    if (coverArt == null || _config == null) {
      return '';
    }
    if (coverArt.startsWith('http://') || coverArt.startsWith('https://')) {
      return coverArt;
    }
    _ensureStableAuthParams();

    final params = Map<String, String>.from(
      _stableAuthParams ?? _getAuthParams(),
    );
    params['id'] = coverArt;
    if (size > 0) {
      params['size'] = size.toString();
    }

    if (_config!.selectedMusicFolderIds.isNotEmpty) {
      params['musicFolderId'] = _config!.selectedMusicFolderIds.first;
    }

    final queryString = params.entries
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');

    return '$activeBaseUrl/rest/getCoverArt?$queryString';
  }

  String getDownloadUrl(String songId) {
    return _buildUrl('download', {'id': songId});
  }

  String getStreamUrl(String songId, {int? maxBitRate, String? format}) {
    if (_jellyfin != null) {
      return _jellyfin!
          .getStreamUrl(songId, maxBitRate: maxBitRate, format: format);
    }
    if (_youtube != null) return _youtube!.getStreamUrl(songId);
    final params = <String, String>{'id': songId};
    if (maxBitRate != null && maxBitRate > 0) {
      params['maxBitRate'] = maxBitRate.toString();
    }
    if (format != null && format.isNotEmpty && format != 'raw') {
      params['format'] = format;
    }
    return _buildUrl('stream', params);
  }

  Future<List<Artist>> getArtists() async {
    if (_jellyfin != null) return _jellyfin!.getArtists();
    if (_youtube != null) return _youtube!.getArtists();
    final response = await _request('getArtists');
    final rawArtists = <Artist>[];

    final artistsData = response['artists']?['index'];
    if (artistsData is List) {
      for (final index in artistsData) {
        final indexArtists = index['artist'];
        if (indexArtists is List) {
          for (final a in indexArtists) {
            if (a is! Map<String, dynamic>) continue;

            final participants = ArtistRef.parseList(a['artists']);
            if (participants != null && participants.length > 1) {
              for (final p in participants) {
                rawArtists.add(Artist(
                  id: p.id.isNotEmpty ? p.id : a['id']?.toString() ?? '',
                  name: p.name,
                  coverArt: p.effectiveCoverArt ?? a['coverArt']?.toString(),
                  albumCount: a['albumCount'] as int?,
                  artistImageUrl: a['artistImageUrl']?.toString(),
                ));
              }
              continue;
            }

            final name = a['name']?.toString() ?? '';
            final splits = ArtistRef.splitArtistNames(name);
            if (splits.length > 1) {
              for (final s in splits) {
                rawArtists.add(Artist(
                  id: a['id']?.toString() ?? '',
                  name: s,
                  coverArt: a['coverArt']?.toString(),
                  albumCount: a['albumCount'] as int?,
                  artistImageUrl: a['artistImageUrl']?.toString(),
                ));
              }
            } else {
              rawArtists.add(Artist.fromJson(a));
            }
          }
        }
      }
    }

    final uniqueMap = <String, Artist>{};
    for (final artist in rawArtists) {
      final key = artist.name.trim().toLowerCase();
      if (key.isEmpty) continue;
      if (!uniqueMap.containsKey(key)) {
        uniqueMap[key] = artist;
      } else {
        final existing = uniqueMap[key]!;
        if ((existing.id.isEmpty && artist.id.isNotEmpty) ||
            (existing.coverArt == null && artist.coverArt != null)) {
          uniqueMap[key] = Artist(
            id: artist.id.isNotEmpty ? artist.id : existing.id,
            name: existing.name,
            coverArt: artist.coverArt ?? existing.coverArt,
            albumCount: (existing.albumCount ?? 0) + (artist.albumCount ?? 0),
            artistImageUrl: artist.artistImageUrl ?? existing.artistImageUrl,
          );
        }
      }
    }

    final result = uniqueMap.values.toList();
    result.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return result;
  }

  Future<List<Song>> getAllSongs() async {
    if (_jellyfin != null) return _jellyfin!.getAllSongs();

    return [];
  }

  Future<Artist> getArtist(String id) async {
    if (_youtube != null) return _youtube!.getArtist(id);
    final response = await _request('getArtist', {'id': id});
    return Artist.fromJson(response['artist'] as Map<String, dynamic>);
  }

  Future<ArtistInfo?> getArtistInfo(String id) async {
    if (_youtube != null) return _youtube!.getArtistInfo(id);
    try {
      final response = await _request('getArtistInfo2', {'id': id});
      if (response['artistInfo2'] != null) {
        return ArtistInfo.fromJson(
            response['artistInfo2'] as Map<String, dynamic>);
      }
    } catch (_) {}

    try {
      final response = await _request('getArtistInfo', {'id': id});
      if (response['artistInfo'] != null) {
        return ArtistInfo.fromJson(
            response['artistInfo'] as Map<String, dynamic>);
      }
    } catch (_) {}

    return null;
  }

  Future<List<Album>> getAlbumList({
    String type = 'recent',
    int size = 20,
    int offset = 0,
  }) async {
    if (_jellyfin != null) {
      return _jellyfin!.getAlbumList(type: type, size: size, offset: offset);
    }
    if (_youtube != null) {
      return _youtube!.getAlbumList(type: type, size: size, offset: offset);
    }
    final response = await _request('getAlbumList2', {
      'type': type,
      'size': size.toString(),
      'offset': offset.toString(),
    });

    final albumsData =
        response['albumList2']?['album'] ?? response['albumList']?['album'];
    if (albumsData is List) {
      return albumsData
          .map((a) => Album.fromJson(a as Map<String, dynamic>))
          .toList();
    } else if (albumsData is Map<String, dynamic>) {
      return [Album.fromJson(albumsData)];
    }

    return [];
  }

  Future<Album> getAlbum(String id) async {
    if (_jellyfin != null) return _jellyfin!.getAlbum(id);
    if (_youtube != null) return _youtube!.getAlbum(id);
    final response = await _request('getAlbum', {'id': id});
    return Album.fromJson(response['album'] as Map<String, dynamic>);
  }

  Future<List<Song>> getAlbumSongs(String albumId) async {
    if (_jellyfin != null) return _jellyfin!.getAlbumSongs(albumId);
    if (_youtube != null) return _youtube!.getAlbumSongs(albumId);
    final response = await _request('getAlbum', {'id': albumId});
    final songsData = response['album']?['song'];
    if (songsData is List) {
      return songsData
          .map((s) => Song.fromJson(s as Map<String, dynamic>))
          .toList();
    } else if (songsData is Map<String, dynamic>) {
      return [Song.fromJson(songsData)];
    }
    return [];
  }

  Future<List<Album>> getArtistAlbums(String artistId) async {
    if (_jellyfin != null) return _jellyfin!.getArtistAlbums(artistId);
    if (_youtube != null) return _youtube!.getArtistAlbums(artistId);
    final response = await _request('getArtist', {'id': artistId});
    final albumsData = response['artist']?['album'];
    if (albumsData is List) {
      return albumsData
          .map((a) => Album.fromJson(a as Map<String, dynamic>))
          .toList();
    }
    return [];
  }

  Future<List<Playlist>> getPlaylists() async {
    if (_jellyfin != null) return _jellyfin!.getPlaylists();
    if (_youtube != null) return _youtube!.getPlaylists();
    final response = await _request('getPlaylists');
    final playlistsData = response['playlists']?['playlist'];
    if (playlistsData is List) {
      return playlistsData
          .map((p) => Playlist.fromJson(p as Map<String, dynamic>))
          .toList();
    }
    return [];
  }

  Future<Playlist> getPlaylist(String id) async {
    if (_jellyfin != null) return _jellyfin!.getPlaylist(id);
    if (_youtube != null) return _youtube!.getPlaylist(id);
    final response = await _request('getPlaylist', {'id': id});
    return Playlist.fromJson(response['playlist'] as Map<String, dynamic>);
  }

  Future<void> createPlaylist({
    required String name,
    String? comment,
    List<String>? songIds,
  }) async {
    if (_jellyfin != null) {
      await _jellyfin!
          .createPlaylist(name: name, comment: comment, songIds: songIds);
      return;
    }
    if (_youtube != null) {
      await _youtube!
          .createPlaylist(name: name, comment: comment, songIds: songIds);
      return;
    }

    String url = _buildUrl('createPlaylist', {'name': name});
    if (songIds != null && songIds.isNotEmpty) {
      for (final songId in songIds) {
        url += '&songId=${Uri.encodeComponent(songId)}';
      }
    }

    try {
      final response = await _dio.get(url);
      final data = response.data;

      final decoded = data is String ? json.decode(data) : data;
      final subsonicResponse = decoded['subsonic-response'];
      if (subsonicResponse == null) {
        throw Exception('Invalid response format');
      }

      if (subsonicResponse['status'] != 'ok') {
        final error = subsonicResponse['error'];
        throw Exception(error?['message'] ?? 'Unknown error');
      }
    } on DioException catch (e) {
      throw Exception('Network error: ${e.message}');
    }
  }

  Future<void> updatePlaylist({
    required String playlistId,
    String? name,
    String? comment,
    List<String>? songIdsToAdd,
    List<int>? songIndexesToRemove,
  }) async {
    if (_youtube != null) {
      await _youtube!.updatePlaylist(
        playlistId: playlistId,
        name: name,
        comment: comment,
        songIdsToAdd: songIdsToAdd,
        songIndexesToRemove: songIndexesToRemove,
      );
      return;
    }
    final params = <String, String>{'playlistId': playlistId};
    if (name != null) params['name'] = name;
    if (comment != null) params['comment'] = comment;

    String url = _buildUrl('updatePlaylist', params);

    if (songIdsToAdd != null && songIdsToAdd.isNotEmpty) {
      for (final songId in songIdsToAdd) {
        url += '&songIdToAdd=${Uri.encodeComponent(songId)}';
      }
    }

    if (songIndexesToRemove != null && songIndexesToRemove.isNotEmpty) {
      for (final index in songIndexesToRemove) {
        url += '&songIndexToRemove=${Uri.encodeComponent(index.toString())}';
      }
    }

    debugPrint('updatePlaylist URL: ${_sanitizeUrl(url)}');

    try {
      final response = await _dio.get(url);
      final data = response.data;

      final decoded = data is String ? json.decode(data) : data;
      final subsonicResponse = decoded['subsonic-response'];
      if (subsonicResponse == null) {
        throw Exception('Invalid response format');
      }

      if (subsonicResponse['status'] != 'ok') {
        final error = subsonicResponse['error'];
        throw Exception(error?['message'] ?? 'Unknown error');
      }

      debugPrint('updatePlaylist successful');
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status != null && status >= 500) {
        throw Exception(
            'Server error ($status). The server failed to process the request.');
      }
      throw Exception('Network error. Check your connection.');
    }
  }

  Future<void> deletePlaylist(String id) async {
    if (_jellyfin != null) {
      await _jellyfin!.deletePlaylist(id);
      return;
    }
    if (_youtube != null) {
      await _youtube!.deletePlaylist(id);
      return;
    }
    await _request('deletePlaylist', {'id': id});
  }

  Future<SearchResult> search(
    String query, {
    int artistCount = 20,
    int albumCount = 20,
    int songCount = 20,
  }) async {
    if (_jellyfin != null) {
      return _jellyfin!.search(query,
          songCount: songCount,
          albumCount: albumCount,
          artistCount: artistCount);
    }
    if (_youtube != null) {
      return _youtube!.search(query,
          songCount: songCount,
          albumCount: albumCount,
          artistCount: artistCount);
    }
    final response = await _request('search3', {
      'query': query,
      'artistCount': artistCount.toString(),
      'albumCount': albumCount.toString(),
      'songCount': songCount.toString(),
    });

    final searchResult = response['searchResult3'];
    debugPrint('SubsonicService: search3 response: searchResult=$searchResult');

    var artistList = searchResult?['artist'];
    var albumList = searchResult?['album'];
    var songList = searchResult?['song'];

    if (artistList != null && artistList is! List) {
      artistList = [artistList];
    }
    if (albumList != null && albumList is! List) {
      albumList = [albumList];
    }
    if (songList != null && songList is! List) {
      songList = [songList];
    }

    final artists = (artistList as List?)
            ?.map((a) => Artist.fromJson(a as Map<String, dynamic>))
            .toList() ??
        [];

    final albums = (albumList as List?)
            ?.map((a) => Album.fromJson(a as Map<String, dynamic>))
            .toList() ??
        [];

    final songs = (songList as List?)
            ?.map((s) => Song.fromJson(s as Map<String, dynamic>))
            .toList() ??
        [];

    debugPrint(
        'SubsonicService: search3 parsed: ${artists.length} artists, ${albums.length} albums, ${songs.length} songs');
    return SearchResult(artists: artists, albums: albums, songs: songs);
  }

  Future<List<Song>> getRandomSongs({int size = 20, String? genre}) async {
    if (_jellyfin != null) {
      return _jellyfin!.getRandomSongs(size: size, genre: genre);
    }
    if (_youtube != null) {
      return _youtube!.getRandomSongs(size: size, genre: genre);
    }
    final params = <String, String>{'size': size.toString()};
    if (genre != null) params['genre'] = genre;

    final response = await _request('getRandomSongs', params);
    final songsData = response['randomSongs']?['song'];
    if (songsData is List) {
      return songsData
          .map((s) => Song.fromJson(s as Map<String, dynamic>))
          .toList();
    }
    return [];
  }

  Future<void> star({String? id, String? albumId, String? artistId}) async {
    if (_jellyfin != null) {
      await _jellyfin!.star(id: id, albumId: albumId, artistId: artistId);
      return;
    }
    if (_youtube != null) {
      await _youtube!.star(id: id, albumId: albumId, artistId: artistId);
      return;
    }
    final params = <String, String>{};
    if (id != null) params['id'] = id;
    if (albumId != null) params['albumId'] = albumId;
    if (artistId != null) params['artistId'] = artistId;
    await _starOrQueue('star', params);
  }

  Future<void> unstar({String? id, String? albumId, String? artistId}) async {
    if (_jellyfin != null) {
      await _jellyfin!.unstar(id: id, albumId: albumId, artistId: artistId);
      return;
    }
    if (_youtube != null) {
      await _youtube!.unstar(id: id, albumId: albumId, artistId: artistId);
      return;
    }
    final params = <String, String>{};
    if (id != null) params['id'] = id;
    if (albumId != null) params['albumId'] = albumId;
    if (artistId != null) params['artistId'] = artistId;
    await _starOrQueue('unstar', params);
  }

  /// Kept per account (server and username): two accounts on one server share song ids, so a star kept while
  /// one was signed in must never be sent as the other.
  String get _keyPendingStars =>
      'pending_stars:${_config?.serverUrl ?? ''}|${_config?.username ?? ''}';

  /// Where pending stars were kept before they were kept per account. They are taken as the account's that
  /// is signed in when they are first read, the one most likely to have made them.
  static const _keyPendingStarsUnowned = 'pending_stars';

  /// Sends a star or unstar now or, when the server cannot be reached, keeps it for [flushPendingStars].
  /// One pending action per item: the latest wins, and one that reaches the server clears the older one,
  /// which would otherwise be replayed over it later.
  Future<void> _starOrQueue(String op, Map<String, String> params) =>
      _serializeStars(() => _starOrQueueNow(op, params));

  Future<void> _starOrQueueNow(String op, Map<String, String> params) async {
    final key = _starKey(params);
    try {
      await _request(op, params);
      await _setPendingStar(key, null);
    } on ServerUnreachableException {
      await _setPendingStar(key, {'op': op, 'params': params});
      debugPrint('[Subsonic] $op $key kept until the server is reachable');
    }
  }

  /// Sends the stars and unstars made while the server was unreachable. Stops at the first one that still
  /// cannot reach it; one the server refuses is dropped, loudly, since retrying cannot change the answer.
  Future<void> flushPendingStars() => _serializeStars(_flushPendingStarsNow);

  /// Star actions and flushes run one at a time: interleaved, a flush could replay an action the user has
  /// just reversed, or a read-modify-write of the pending map could lose the other's entry.
  Future<void> _serializeStars(Future<void> Function() action) {
    final run = _starChain.then((_) => action());
    _starChain = run.catchError((_) {});
    return run;
  }

  Future<void> _starChain = Future.value();

  Future<void> _flushPendingStarsNow() async {
    if (!isConfigured || _jellyfin != null || _youtube != null) return;
    final pending = await _pendingStars();
    for (final entry in pending.entries) {
      final op = entry.value['op'] as String;
      final params = Map<String, String>.from(entry.value['params'] as Map);
      try {
        await _request(op, params);
      } on ServerUnreachableException {
        return;
      } catch (e) {
        debugPrint('[Subsonic] pending $op ${entry.key} refused, dropped: $e');
      }
      await _setPendingStar(entry.key, null);
    }
  }

  /// Whether the server has song [id] starred, for correcting a copy that may be stale. Null when it cannot
  /// say: not a Subsonic server, unreachable, or a star or unstar of the song still waiting to be sent, which
  /// is newer than anything the server holds. It runs in line with star actions, so it never reads the server
  /// between a tap and the request that tap sends.
  Future<bool?> serverStarred(String id) async {
    if (_jellyfin != null || _youtube != null) return null;
    bool? starred;
    try {
      await _serializeStars(() async {
        if ((await _pendingStars()).containsKey(_starKey({'id': id}))) return;
        final song = (await _request('getSong', {'id': id}))['song'];
        if (song is Map<String, dynamic>) starred = song['starred'] != null;
      });
    } catch (e) {
      debugPrint('[Subsonic] getSong $id for its star failed: $e');
      return null;
    }
    return starred;
  }

  static String _starKey(Map<String, String> params) =>
      (params.entries.map((e) => '${e.key}=${e.value}').toList()..sort())
          .join('&');

  Future<Map<String, Map<String, dynamic>>> _pendingStars() async {
    final prefs = await SharedPreferences.getInstance();
    final unowned = prefs.getString(_keyPendingStarsUnowned);
    if (unowned != null && _config != null) {
      if (prefs.getString(_keyPendingStars) == null) {
        await prefs.setString(_keyPendingStars, unowned);
      }
      await prefs.remove(_keyPendingStarsUnowned);
    }
    final raw = prefs.getString(_keyPendingStars);
    if (raw == null) return {};
    return (json.decode(raw) as Map<String, dynamic>)
        .map((k, v) => MapEntry(k, v as Map<String, dynamic>));
  }

  Future<void> _setPendingStar(String key, Map<String, dynamic>? value) async {
    final pending = await _pendingStars();
    if (value == null) {
      if (pending.remove(key) == null) return;
    } else {
      pending[key] = value;
    }
    await (await SharedPreferences.getInstance())
        .setString(_keyPendingStars, json.encode(pending));
  }

  Future<void> setRating(String id, int rating) async {
    if (rating < 0 || rating > 5) {
      throw ArgumentError('Rating must be between 0 and 5');
    }
    await _request('setRating', {'id': id, 'rating': rating.toString()});
  }

  Future<SearchResult> getStarred() async {
    if (_jellyfin != null) return _jellyfin!.getStarred();
    if (_youtube != null) return _youtube!.getStarred();
    final response = await _request('getStarred2');
    final starred = response['starred2'];

    final artists = (starred?['artist'] as List?)
            ?.map((a) => Artist.fromJson(a as Map<String, dynamic>))
            .toList() ??
        [];

    final albums = (starred?['album'] as List?)
            ?.map((a) => Album.fromJson(a as Map<String, dynamic>))
            .toList() ??
        [];

    final songs = (starred?['song'] as List?)
            ?.map((s) => Song.fromJson(s as Map<String, dynamic>))
            .toList() ??
        [];

    return SearchResult(artists: artists, albums: albums, songs: songs);
  }

  Future<void> scrobble(String id, {bool submission = true}) async {
    if (_jellyfin != null) {
      await _jellyfin!.scrobble(id, submission: submission);
      return;
    }
    if (_youtube != null) {
      await _youtube!.scrobble(id, submission: submission);
      return;
    }
    await _request('scrobble', {'id': id, 'submission': submission.toString()});
  }

  /// OpenSubsonic `reportPlayback`: where a listen to [id] stands ([state] is starting, playing, paused or
  /// stopped). Plays are submitted by [scrobble], so the server is told not to count one from this report. A
  /// listen played from the isolated playlist [playlistId] counts there only.
  Future<void> reportPlayback(String id, String state, Duration position,
      {String? playlistId}) async {
    await _request('reportPlayback', {
      'mediaId': id,
      'mediaType': 'song',
      'positionMs': position.inMilliseconds.toString(),
      'state': state,
      'ignoreScrobble': 'true',
      if (playlistId != null) 'unimousePlaylistId': playlistId,
    });
  }

  Future<Map<String, dynamic>?> getLyrics({
    String? artist,
    String? title,
    String? id,
    int? duration,
  }) async {
    if (_jellyfin != null && id != null) {
      final result = await _jellyfin!.getLyrics(id);
      if (result != null && result.containsKey('value')) return result;
    }
    if (_youtube != null) {
      if (title != null && title.isNotEmpty) {
        final lrc = await LrcLibService().searchLyrics(
          artist: artist,
          title: title,
          durationSeconds: duration,
        );
        if (lrc != null) return lrc;
      }
      if (id != null && id.isNotEmpty) {
        return await getLyricsBySongId(id);
      }
      return null;
    }
    if (id != null && id.isNotEmpty) {
      final songLyrics = await getLyricsBySongId(id);
      if (songLyrics != null &&
          songLyrics['structuredLyrics'] is List &&
          (songLyrics['structuredLyrics'] as List).isNotEmpty) {
        return songLyrics;
      }
    }
    try {
      final params = <String, String>{};
      if (artist != null) params['artist'] = artist;
      if (title != null) params['title'] = title;

      final response = await _request('getLyrics', params);
      final lyrics = response['lyrics'] as Map<String, dynamic>?;
      if (lyrics != null && lyrics.isNotEmpty) return lyrics;
    } catch (_) {}

    if (title != null && title.isNotEmpty) {
      return await LrcLibService().searchLyrics(
        artist: artist,
        title: title,
        durationSeconds: duration,
      );
    }
    return null;
  }

  Future<Map<String, dynamic>?> getLyricsBySongId(String songId) async {
    if (_jellyfin != null) {
      final result = await _jellyfin!.getLyrics(songId);
      if (result != null && result.containsKey('structuredLyrics')) {
        return result;
      }
      return null;
    }
    if (_youtube != null) {
      final song = await LibraryDatabaseService().getSong(songId);
      if (song != null && song.title.isNotEmpty) {
        final lrc = await LrcLibService().searchLyrics(
          artist: song.artist,
          title: song.title,
          durationSeconds: song.duration,
        );
        if (lrc != null) return lrc;
      }
      final info = await YtDlpService().getVideoInfo(songId);
      if (info != null &&
          (info['title'] != null || info['fulltitle'] != null)) {
        final title = (info['title'] ?? info['fulltitle']) as String;
        final artist = info['artist'] ?? info['uploader'] ?? info['channel'];
        return await LrcLibService().searchLyrics(
          artist: artist as String?,
          title: title,
          durationSeconds: info['duration'] as int?,
        );
      }
      return null;
    }
    try {
      final response = await _request('getLyricsBySongId', {'id': songId});
      return response['lyricsList'] as Map<String, dynamic>?;
    } catch (e) {
      return null;
    }
  }

  Future<List<Genre>> getGenres() async {
    if (_jellyfin != null) return _jellyfin!.getGenres();
    if (_youtube != null) return _youtube!.getGenres();
    final response = await _request('getGenres');
    final genresData = response['genres']?['genre'];
    if (genresData is List) {
      return genresData
          .map((g) => Genre.fromJson(g as Map<String, dynamic>))
          .where((g) => g.value.isNotEmpty)
          .toList()
        ..sort((a, b) => a.value.compareTo(b.value));
    }
    return [];
  }

  Future<List<Song>> getSongsByGenre(
    String genre, {
    int count = 50,
    int offset = 0,
  }) async {
    if (_jellyfin != null) {
      return _jellyfin!.getSongsByGenre(genre, size: count, offset: offset);
    }
    if (_youtube != null) {
      return _youtube!.getSongsByGenre(genre, size: count, offset: offset);
    }
    final response = await _request('getSongsByGenre', {
      'genre': genre,
      'count': count.toString(),
      'offset': offset.toString(),
    });
    final songsData = response['songsByGenre']?['song'];
    if (songsData is List) {
      return songsData
          .map((s) => Song.fromJson(s as Map<String, dynamic>))
          .toList();
    }
    return [];
  }

  Future<List<Album>> getAlbumsByGenre(
    String genre, {
    int size = 50,
    int offset = 0,
  }) async {
    if (_jellyfin != null) {
      return _jellyfin!.getAlbumsByGenre(genre, size: size, offset: offset);
    }
    if (_youtube != null) {
      return _youtube!.getAlbumsByGenre(genre, size: size, offset: offset);
    }
    try {
      final response = await _request('getAlbumList2', {
        'type': 'byGenre',
        'genre': genre,
        'size': size.toString(),
        'offset': offset.toString(),
      });
      final albumsData = response['albumList2']?['album'];
      if (albumsData is List) {
        return albumsData
            .map((a) => Album.fromJson(a as Map<String, dynamic>))
            .toList();
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  Future<Map<String, dynamic>> jukeboxControl(
    String action, {
    int? index,
    int? offset,
    List<String>? ids,
    double? gain,
  }) async {
    final params = <String, String>{'action': action};
    if (index != null) params['index'] = index.toString();
    if (offset != null) params['offset'] = offset.toString();
    if (gain != null) params['gain'] = gain.toStringAsFixed(2);

    String url = _buildUrl('jukeboxControl', params);
    if (ids != null) {
      for (final id in ids) {
        url += '&id=${Uri.encodeComponent(id)}';
      }
    }

    try {
      final response = await _dio.get(url);
      final data = response.data;
      final sr = data is String
          ? json.decode(data)['subsonic-response']
          : data['subsonic-response'];
      if (sr == null || sr['status'] != 'ok') {
        throw Exception(sr?['error']?['message'] ?? 'Jukebox error');
      }
      return sr['jukeboxStatus'] as Map<String, dynamic>? ??
          sr['jukeboxPlaylist'] as Map<String, dynamic>? ??
          {};
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status != null && status >= 500) {
        throw Exception(
            'Server error ($status). The server failed to process the request.');
      }
      throw Exception('Network error. Check your connection.');
    }
  }

  Future<Map<String, dynamic>> jukeboxGet() => jukeboxControl('get');
  Future<Map<String, dynamic>> jukeboxStatus() => jukeboxControl('status');
  Future<Map<String, dynamic>> jukeboxStart() => jukeboxControl('start');
  Future<Map<String, dynamic>> jukeboxStop() => jukeboxControl('stop');
  Future<Map<String, dynamic>> jukeboxSkip(int index, {int offset = 0}) =>
      jukeboxControl('skip', index: index, offset: offset);
  Future<Map<String, dynamic>> jukeboxAdd(List<String> ids) =>
      jukeboxControl('add', ids: ids);
  Future<Map<String, dynamic>> jukeboxClear() => jukeboxControl('clear');
  Future<Map<String, dynamic>> jukeboxSet(List<String> ids) =>
      jukeboxControl('set', ids: ids);
  Future<Map<String, dynamic>> jukeboxShuffle() => jukeboxControl('shuffle');
  Future<Map<String, dynamic>> jukeboxRemove(int index) =>
      jukeboxControl('remove', index: index);
  Future<Map<String, dynamic>> jukeboxSetGain(double gain) =>
      jukeboxControl('setGain', gain: gain);

  Future<List<RadioStation>> getInternetRadioStations() async {
    try {
      final response = await _request('getInternetRadioStations');
      final stationsData =
          response['internetRadioStations']?['internetRadioStation'];
      if (stationsData is List) {
        return stationsData
            .map((s) => RadioStation.fromJson(s as Map<String, dynamic>))
            .toList();
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  Future<void> createInternetRadioStation({
    required String name,
    required String streamUrl,
    String? homePageUrl,
  }) async {
    final params = <String, String>{'name': name, 'streamUrl': streamUrl};
    if (homePageUrl != null && homePageUrl.isNotEmpty) {
      params['homepageUrl'] = homePageUrl;
    }
    await _request('createInternetRadioStation', params);
  }

  Future<void> updateInternetRadioStation({
    required String id,
    required String name,
    required String streamUrl,
    String? homePageUrl,
  }) async {
    final params = <String, String>{
      'id': id,
      'name': name,
      'streamUrl': streamUrl,
    };
    if (homePageUrl != null && homePageUrl.isNotEmpty) {
      params['homepageUrl'] = homePageUrl;
    }
    await _request('updateInternetRadioStation', params);
  }

  Future<void> deleteInternetRadioStation(String id) async {
    await _request('deleteInternetRadioStation', {'id': id});
  }

  Future<List<Song>> getSimilarSongs(String id, {int count = 50}) async {
    if (_jellyfin != null) return _jellyfin!.getSimilarSongs(id, count: count);
    if (_youtube != null) return _youtube!.getSimilarSongs(id, count: count);
    try {
      final response = await _request('getSimilarSongs2', {
        'id': id,
        'count': count.toString(),
      });
      final songsData = response['similarSongs2']?['song'];
      if (songsData is List) {
        return songsData
            .map((s) => Song.fromJson(s as Map<String, dynamic>))
            .toList();
      }
      return [];
    } catch (e) {
      try {
        final response = await _request('getSimilarSongs', {
          'id': id,
          'count': count.toString(),
        });
        final songsData = response['similarSongs']?['song'];
        if (songsData is List) {
          return songsData
              .map((s) => Song.fromJson(s as Map<String, dynamic>))
              .toList();
        }
      } catch (_) {}
      return [];
    }
  }

  Future<List<Song>> getArtistTopSongs(
    String artistId, {
    int count = 50,
  }) async {
    if (_jellyfin != null) {
      return _jellyfin!.getArtistTopSongs(artistId, count: count);
    }
    if (_youtube != null) {
      return _youtube!.getArtistTopSongs(artistId, count: count);
    }
    try {
      final artist = await getArtist(artistId);

      final response = await _request('getTopSongs', {
        'artist': artist.name,
        'count': count.toString(),
      });
      final songsData = response['topSongs']?['song'];
      if (songsData is List) {
        return songsData
            .map((s) => Song.fromJson(s as Map<String, dynamic>))
            .toList();
      }
      return [];
    } catch (e) {
      try {
        final albums = await getArtistAlbums(artistId);
        if (albums.isEmpty) return [];

        final songs = <Song>[];
        for (final album in albums.take(3)) {
          final albumSongs = await getAlbumSongs(album.id);
          songs.addAll(albumSongs);
          if (songs.length >= count) break;
        }
        return songs.take(count).toList();
      } catch (_) {
        return [];
      }
    }
  }
}

class SearchResult {
  final List<Artist> artists;
  final List<Album> albums;
  final List<Song> songs;
  final List<Song>? youtubeVideos;

  SearchResult({
    required this.artists,
    required this.albums,
    required this.songs,
    this.youtubeVideos,
  });

  bool get isEmpty =>
      artists.isEmpty &&
      albums.isEmpty &&
      songs.isEmpty &&
      (youtubeVideos == null || youtubeVideos!.isEmpty);
}

class _TlsHttpOverrides extends HttpOverrides {
  final HttpClient Function() _factory;

  _TlsHttpOverrides(this._factory);

  @override
  HttpClient createHttpClient(SecurityContext? context) => _factory();
}

class _RealHttpOverrides extends HttpOverrides {}
