import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'subsonic_service.dart';

/// The server's isolated playlists: songs played from one count only within it (its own plays, skips and likes,
/// none of the user's counts elsewhere), and its songs stay out of Smart Shuffle and song radio elsewhere unless
/// starred. Which playlists are isolated, and their songs, are kept per server, so the songs stay out offline
/// too; the record within a playlist is asked of the server when needed.
class IsolatedPlaylists extends ChangeNotifier {
  IsolatedPlaylists(this._service);

  final SubsonicService _service;

  /// How long the list fetched is used before [refresh] asks the server again.
  static const fresh = Duration(hours: 1);

  Map<String, Set<String>> _songs = const {};
  String? _server;
  DateTime? _fetched;
  final Map<String, Map<String, PlaylistListening>> _records = {};

  bool isIsolated(String playlistId) => _songs.containsKey(playlistId);

  /// The songs of isolated playlist [playlistId].
  Set<String> songsOf(String playlistId) => _songs[playlistId] ?? const {};

  /// Whether song [songId] is in an isolated playlist.
  bool holdsSong(String songId) => _songs.values.any((s) => s.contains(songId));

  /// The user's record within [playlistId], by song, as last fetched ([refreshRecord]).
  Map<String, PlaylistListening> recordOf(String playlistId) =>
      _records[playlistId] ?? const {};

  bool hasRecord(String playlistId) => _records.containsKey(playlistId);

  bool isLiked(String playlistId, String songId) =>
      recordOf(playlistId)[songId]?.liked ?? false;

  static String _key(String server) => 'isolated_playlists:$server';

  /// Takes the list kept for the server signed in to, then asks the server unless it was fetched within [fresh]
  /// (or [force]). Only a complete answer replaces it: a lookup that fails (offline) leaves the list kept.
  Future<void> refresh({bool force = false}) async {
    final server = _service.config?.serverUrl;
    if (server == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (server != _server) {
      _server = server;
      _fetched = null;
      _records.clear();
      _songs = _decode(prefs.getString(_key(server)));
      notifyListeners();
    }
    final last = _fetched;
    if (!force && last != null && DateTime.now().difference(last) < fresh) {
      return;
    }
    try {
      final songs = <String, Set<String>>{};
      if (await _service.hasIsolatedPlaylists()) {
        for (final p in await _service.getPlaylists()) {
          if (!p.isolated) continue;
          final full = await _service.getPlaylist(p.id);
          songs[p.id] = {for (final s in full.songs ?? const <Song>[]) s.id};
        }
      }
      if (_service.config?.serverUrl != server) return;
      _songs = songs;
      _fetched = DateTime.now();
      await prefs.setString(_key(server),
          jsonEncode({for (final e in songs.entries) e.key: e.value.toList()}));
      notifyListeners();
    } catch (e) {
      debugPrint('[IsolatedPlaylists] not refreshed: $e');
    }
  }

  /// Isolates [playlist] ([isolated] true) on the server, or ends its isolation, and takes the change here.
  Future<void> setIsolated(Playlist playlist, bool isolated) async {
    await _service.setPlaylistIsolated(playlist.id, isolated);
    await refresh(force: true);
  }

  /// Fetches the user's record within [playlistId]. A lookup that fails leaves the record fetched before.
  Future<void> refreshRecord(String playlistId) async {
    try {
      final record = await _service.getPlaylistListening(playlistId);
      _records[playlistId] = {for (final r in record) r.songId: r};
      notifyListeners();
    } catch (e) {
      debugPrint('[IsolatedPlaylists] record of $playlistId not fetched: $e');
    }
  }

  /// Likes song [songId] within [playlistId], or takes the like back. Shown at once; put back, and rethrown,
  /// when the server refuses.
  Future<void> like(String playlistId, String songId, bool liked) async {
    final record = _records.putIfAbsent(playlistId, () => {});
    final before = record[songId];
    record[songId] =
        (before ?? PlaylistListening(songId: songId)).withLiked(liked);
    notifyListeners();
    try {
      await _service.likeInPlaylist(songId, playlistId, liked);
    } catch (e) {
      if (before == null) {
        record.remove(songId);
      } else {
        record[songId] = before;
      }
      notifyListeners();
      rethrow;
    }
  }

  static Map<String, Set<String>> _decode(String? saved) {
    if (saved == null) return const {};
    try {
      return {
        for (final e in (jsonDecode(saved) as Map<String, dynamic>).entries)
          e.key: {for (final id in e.value as List<dynamic>) id as String}
      };
    } catch (e) {
      debugPrint('[IsolatedPlaylists] kept list unreadable: $e');
      return const {};
    }
  }
}
