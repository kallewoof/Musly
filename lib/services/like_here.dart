import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../providers/player_provider.dart';
import 'subsonic_service.dart';

/// Whether a context is on now (a workout the gym app reported, being home) and whether the playing song is
/// liked in it, for the "like here" button. Asked again when the song changes, when the app returns to the
/// foreground, and every [refreshEvery], since a workout starts or ends while the app is open.
class LikeHere extends ChangeNotifier with WidgetsBindingObserver {
  LikeHere(this._player, this._service);

  final PlayerProvider _player;
  final SubsonicService _service;

  static const refreshEvery = Duration(minutes: 2);

  String? _songId;
  List<String> _active = const [];
  List<String> _liked = const [];
  Timer? _timer;

  /// The contexts on now; empty when none is (the button is then not offered).
  List<String> get active => _active;

  /// Whether the playing song is liked in every context on now.
  bool get likedHere =>
      _active.isNotEmpty && _active.every((c) => _liked.contains(c));

  void start() {
    _player.addListener(_onChange);
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(refreshEvery, (_) => refresh());
    _onChange();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _player.removeListener(_onChange);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onChange() {
    final id = _player.currentSong?.id;
    if (id == _songId) return;
    _songId = id;
    _liked = const [];
    unawaited(refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> refresh() async {
    final song = _player.currentSong;
    if (song == null || song.isLocal) {
      _set(const [], const []);
      return;
    }
    try {
      final now = await _service.getContextNow(song.id);
      if (_player.currentSong?.id != song.id) return;
      _set(now?.active ?? const [], now?.liked ?? const []);
    } catch (e) {
      debugPrint('[LikeHere] context not read: $e');
    }
  }

  /// Likes the playing song here, which stars it too, or takes the like here back (the star stays).
  Future<void> toggle() async {
    final song = _player.currentSong;
    if (song == null || _active.isEmpty) return;
    final now = await _service.likeHere(song.id, !likedHere);
    if (_player.currentSong?.id == song.id) _set(now.active, now.liked);
    unawaited(_player.refreshCurrentStar());
  }

  void _set(List<String> active, List<String> liked) {
    if (listEquals(active, _active) && listEquals(liked, _liked)) return;
    _active = active;
    _liked = liked;
    notifyListeners();
  }
}
