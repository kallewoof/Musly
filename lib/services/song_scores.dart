import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_score.dart';
import 'subsonic_service.dart';

/// The server's song scores, kept on the device per server so the car and the kids' mix are filtered offline
/// too.
class SongScores {
  SongScores(this._service);

  final SubsonicService _service;

  /// How long fetched scores are used before [refresh] asks the server again.
  static const fresh = Duration(hours: 1);

  Map<String, SongScore> _byId = const {};
  String? _server;
  DateTime? _fetched;

  /// Whether this server's songs have scores; without them no filter can be applied, and the kids' mix is not
  /// offered.
  bool get available => _byId.isNotEmpty;

  SongScore? operator [](String songId) => _byId[songId];

  static String _key(String server) => 'song_scores:$server';

  /// Takes the scores kept for the server signed in to, then asks the server unless they were fetched within
  /// [fresh]. Only an answer with scores replaces them: a lookup that fails (offline) and a server without the
  /// extension both leave the scores kept, which for a server without the extension are none.
  Future<void> refresh() async {
    final server = _service.config?.serverUrl;
    if (server == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (server != _server) {
      _server = server;
      _fetched = null;
      _byId = _decode(prefs.getString(_key(server)));
    }
    final last = _fetched;
    if (last != null && DateTime.now().difference(last) < fresh) return;
    try {
      final scores = await _service.getSongScores();
      if (scores == null || _service.config?.serverUrl != server) return;
      _byId = scores;
      _fetched = DateTime.now();
      await prefs.setString(_key(server),
          jsonEncode({for (final e in scores.entries) e.key: e.value.toJson()}));
    } catch (e) {
      debugPrint('[SongScores] not refreshed: $e');
    }
  }

  static Map<String, SongScore> _decode(String? saved) {
    if (saved == null) return const {};
    try {
      return {
        for (final e in (jsonDecode(saved) as Map<String, dynamic>).entries)
          e.key: SongScore.fromJson(e.value as Map<String, dynamic>)
      };
    } catch (e) {
      debugPrint('[SongScores] kept scores unreadable: $e');
      return const {};
    }
  }
}
