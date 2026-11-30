import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'subsonic_service.dart';

/// Keeps the user's server-side play queue in step with this device, so playback stopped on one device
/// resumes on another at the same song and position.
///
/// The rules that keep one device from clobbering another:
/// - only a local change is pushed ([markChanged]), never a queue that was merely restored, and never an
///   empty one: a fresh or offline install that goes to the background must not overwrite the queue
///   another device left;
/// - a remote queue is offered ([takeForeign]) only when another install saved it and this install has
///   not yet adopted that save (the server's `changed` stamp, compared for equality only); and
/// - while a local change is still unsent, this device's queue is the newer one: it is pushed instead;
/// - except that a change whose push already failed once is dropped if another install saved after it
///   was made. That compares the server's clock with this device's, so it is used only for a change that
///   waited (offline), where the gap is minutes or hours rather than the clocks' skew.
///
/// Servers without the OpenSubsonic `indexBasedQueue` extension are left alone.
class PlayQueueSync {
  PlayQueueSync(this._service);

  final SubsonicService _service;

  static const _keyAdopted = 'play_queue_adopted_changed';

  _Snapshot? _pending;
  Future<void> _flushChain = Future.value();

  Future<bool> _available() async =>
      _service.isConfigured &&
      !_service.isJellyfin &&
      !_service.isYoutube &&
      (await _service.openSubsonicExtensions()).contains('indexBasedQueue');

  /// The account (server and username) a change is made under; its queue is never sent as another.
  String get _account =>
      '${_service.config?.serverUrl ?? ''}|${_service.config?.username ?? ''}';

  /// The pending change, if it was made under the account signed in now. One made under another account is
  /// dropped: that account's queue is not this one's, and the user left it by switching.
  _Snapshot? get _pendingHere {
    final p = _pending;
    if (p != null && p.account != _account) {
      debugPrint('[PlayQueueSync] change made under another account dropped');
      _pending = null;
      return null;
    }
    return p;
  }

  bool get hasUnsentChange => _pendingHere != null;

  /// Records this device's queue as changed. Nothing is sent until [flush]: the caller decides when a
  /// change is worth a request (pause, backgrounding, a periodic tick). A queue that cannot be pushed
  /// (empty, or playing a local file) discards the older pending change rather than leaving it to be sent.
  void markChanged(List<Song> queue, int currentIndex, Duration position,
      {Map<String, Object?>? state}) {
    _pending = _Snapshot.of(queue, currentIndex, position, state, _account);
  }

  /// Pushes the unsent change, if any, now. A failed push stays pending for the next attempt.
  /// Pushes the pending change, one push at a time: a second caller waits for the first to finish, then takes
  /// whatever is pending by then. Taking a snapshot before an earlier push finished could send an older queue
  /// after a newer one.
  Future<void> flush() {
    final run = _flushChain.then((_) => _flushNow());
    _flushChain = run.catchError((_) {});
    return run;
  }

  Future<void> _flushNow() async {
    final snapshot = _pendingHere;
    if (snapshot == null || !await _available()) return;
    try {
      if (snapshot.failed && await _savedElsewhereSince(snapshot)) {
        debugPrint(
            '[PlayQueueSync] another device saved since; change dropped');
      } else {
        final withState = (await _service.openSubsonicExtensions())
            .contains('unimouseQueueState');
        await _service.savePlayQueue(
            snapshot.songIds, snapshot.currentIndex, snapshot.position,
            state: withState ? snapshot.state : null);
      }
      if (identical(_pending, snapshot)) _pending = null;
    } catch (e) {
      snapshot.failed = true;
      debugPrint('[PlayQueueSync] push failed, kept pending: $e');
    }
  }

  /// The server's queue, when another install saved it after this install last adopted one. Call
  /// [adopted] once it is applied; until then the same queue is offered again.
  Future<bool> _savedElsewhereSince(_Snapshot snapshot) async {
    final remote = await _service.getPlayQueue();
    if (remote == null || remote.changedBy == _service.identity.clientName) {
      return false;
    }
    final changed = DateTime.tryParse(remote.changed);
    return changed != null && changed.isAfter(snapshot.madeAt);
  }

  Future<RemotePlayQueue?> takeForeign() async {
    if (!await _available()) return null;
    if (_pendingHere != null) {
      await flush();
      return null;
    }
    final RemotePlayQueue? remote;
    try {
      remote = await _service.getPlayQueue();
    } catch (e) {
      debugPrint('[PlayQueueSync] fetch failed: $e');
      return null;
    }
    if (remote == null) return null;
    if (remote.changedBy == _service.identity.clientName) return null;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_keyAdopted) == remote.changed) return null;
    return remote;
  }

  Future<void> adopted(RemotePlayQueue remote) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyAdopted, remote.changed);
  }
}

class _Snapshot {
  _Snapshot(
      this.songIds, this.currentIndex, this.position, this.state, this.account)
      : madeAt = DateTime.now();

  final String account;

  final List<String> songIds;
  final int currentIndex;
  final Duration position;
  final Map<String, Object?>? state;
  final DateTime madeAt;
  bool failed = false;

  /// Only server songs can be named to the server; local files are dropped and the index follows the
  /// current song. Null when nothing can be pushed: an empty queue, or a current song that is local.
  static _Snapshot? of(List<Song> queue, int currentIndex, Duration position,
      Map<String, Object?>? state, String account) {
    if (currentIndex < 0 || currentIndex >= queue.length) return null;
    if (queue[currentIndex].isLocal) return null;
    final ids = <String>[];
    var index = -1;
    for (var i = 0; i < queue.length; i++) {
      if (queue[i].isLocal) continue;
      if (i == currentIndex) index = ids.length;
      ids.add(queue[i].id);
    }
    return _Snapshot(ids, index, position, state, account);
  }
}
