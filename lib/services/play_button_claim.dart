import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../providers/player_provider.dart';
import 'playback_log.dart';

/// Makes Musly the app that headphone and lock-screen presses go to whenever it comes to the front, so a press
/// plays here and not in whichever app played last.
///
/// iOS sends those presses to the app that last played sound, not to the one that is open. So the current
/// song is shown, paused, in the media session, and the native side (`ios/Runner/NowPlayingClaimPlugin.swift`)
/// plays a moment of silence. That silence stops whatever another app is playing: opening Musly says this is
/// the app to play with.
class PlayButtonClaim with WidgetsBindingObserver {
  PlayButtonClaim(this._player, {MethodChannel? channel})
      : _channel = channel ??
            const MethodChannel('com.devid.musly/now_playing_claim');

  final PlayerProvider _player;
  final MethodChannel _channel;
  Future<void>? _claiming;
  String? _shownSongId;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _player.addListener(_showAnotherSong);
    // A fresh start has no song to show until the saved queue is back.
    unawaited(_player.queueRestored.then((_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        return claim();
      }
    }));
  }

  void stop() {
    WidgetsBinding.instance.removeObserver(this);
    _player.removeListener(_showAnotherSong);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(claim());
  }

  /// Claims the presses, unless the player has nothing of its own to play. One claim at a time.
  Future<void> claim() =>
      _claiming ??= _claim().whenComplete(() => _claiming = null);

  Future<void> _claim() async {
    if (!_player.showPausedInMediaSession()) return;
    _shownSongId = _player.currentSong?.id;
    try {
      await _channel.invokeMethod<void>('claim');
      unawaited(PlaybackLog.instance.record('play button claimed'));
    } catch (e) {
      unawaited(PlaybackLog.instance.record('play button not claimed: $e'));
    }
  }

  /// The song a press would start can change while paused (another device's queue is taken over): the media
  /// session then shows the new one. The player notifies on every position tick, so this only compares ids.
  void _showAnotherSong() {
    final id = _player.currentSong?.id;
    if (_shownSongId == null || id == _shownSongId || _player.isPlaying) return;
    if (_player.showPausedInMediaSession()) _shownSongId = id;
  }
}
