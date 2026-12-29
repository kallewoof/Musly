import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random, max, pow;
import 'dart:ui' show AppExitResponse;

import 'package:audio_session/audio_session.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../models/models.dart';
import '../services/playback_log.dart';
import '../services/song_scores.dart';
import '../services/isolated_playlists.dart';
import '../services/subsonic_service.dart';
import '../services/offline_service.dart';
import '../services/windows_system_service.dart';
import '../services/recommendation_service.dart';
import '../services/replay_gain_service.dart';
import '../services/auto_dj_service.dart';
import '../services/ytdlp_service.dart';
import '../services/discord_rpc_service.dart';
import '../services/storage_service.dart';
import '../services/cast_service.dart';
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';
import '../services/upnp_service.dart';
import '../services/latest_value_writer.dart';
import '../services/jukebox_service.dart';
import '../services/play_queue_sync.dart';
import '../services/audio_handler.dart';
import '../services/smart_shuffle.dart';
import '../services/fade_settings_service.dart';
import '../services/crossfade_service.dart';

import '../services/transcoding_service.dart';

import '../providers/library_provider.dart';

import '../services/android_auto_service.dart';

enum RepeatMode { off, all, one }

/// What keeps a queue going when it runs low.
enum QueueRefill { none, radio, smartShuffle }

/// Which songs Smart Shuffle draws from: the whole library, or the songs scored as fit for the kids.
enum SmartMix { all, kids }

/// The shuffle button's states, in the order it steps through them.
enum ShuffleState { off, shuffle, smart }

class PlayerProvider extends ChangeNotifier
    with WidgetsBindingObserver
    implements AndroidAutoDelegate {
  final SubsonicService _subsonicService;
  late final StorageService _storageService;
  final MuslyAudioHandler _audioHandler;

  AudioPlayer get _audioPlayer => _audioHandler.player;
  final OfflineService _offlineService = OfflineService();
  final WindowsSystemService _windowsService = WindowsSystemService();
  final ReplayGainService _replayGainService = ReplayGainService();
  final AutoDjService _autoDjService = AutoDjService();
  final CrossfadeService _crossfadeService = CrossfadeService();
  late final DiscordRpcService _discordRpcService;
  final CastService _castService;
  late final UpnpService _upnpService;

  LibraryProvider? _libraryProvider;
  RecommendationService? _recommendationService;

  List<Song> _queue = [];
  int _currentIndex = -1;
  bool _playingNow = false;
  bool get _isPlaying => _playingNow;

  /// Every change of the playing state goes through here, so the listen clock banks the time played before
  /// a pause and starts a fresh interval on resume: a pause is not listening.
  set _isPlaying(bool playing) {
    if (playing == _playingNow) return;
    final now = DateTime.now();
    if (playing) {
      _songPlaybackStartTime = now;
    } else if (_songPlaybackStartTime case final start?) {
      _songAccumulatedPlayTime += now.difference(start);
      _songPlaybackStartTime = null;
    }
    _playingNow = playing;
  }

  bool _isLoading = false;
  bool _shuffleEnabled = false;
  bool _gaplessEnabled = Platform.operatingSystem != 'tizen' &&
      Platform.environment['TIZEN_API_VERSION'] == null;
  final List<String> _shuffleHistory = [];
  RepeatMode _repeatMode = RepeatMode.off;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Song? _currentSong;
  double _volume = 1.0;
  double _lastNonZeroVolume = 1.0;

  /// True when audio renders on another device rather than this phone.
  ///
  /// Derived rather than stored. As a bool assigned from eight places, a single
  /// stale write sent `skipNext()` down its local branch (UI advanced, renderer
  /// kept playing) and made `_updateAndroidAuto()` skip the media-session
  /// update (frozen notification, pause dead over DLNA). Radio is the one real
  /// exception and reuses the existing [_isPlayingRadio] flag.
  bool get _isRenderingRemotely =>
      !_isPlayingRadio &&
      (_castService.isConnected || _upnpService.isConnected);

  String? _resolvedArtworkUrl;

  RadioStation? _currentRadioStation;
  bool _isPlayingRadio = false;
  bool _isRefillingQueue = false;

  /// What keeps the current queue going when it runs low. Set by the action that starts such a queue, and
  /// cleared when any other queue replaces it.
  QueueRefill _refill = QueueRefill.none;
  bool get _isRadioQueue => _refill != QueueRefill.none;

  bool get isRadioQueue => _refill == QueueRefill.radio;
  bool get isSmartShuffle => _refill == QueueRefill.smartShuffle;

  final SmartShuffle _smartShuffle = SmartShuffle();
  static const _smartShuffleBatch = 10;

  /// Why the songs of the current queue are in it, by song id, for the queues an algorithm picked.
  Map<String, PickReason> _pickReasons = {};

  /// Why [songId] is in the current queue, if an algorithm picked it.
  PickReason? pickReasonOf(String songId) => _pickReasons[songId];

  PickReason? get currentPickReason =>
      _currentSong == null ? null : _pickReasons[_currentSong!.id];

  @visibleForTesting
  set debugRefill(QueueRefill refill) => _refill = refill;

  bool _hasPlayedOnce = false;

  DateTime? _songPlaybackStartTime;
  Duration _songAccumulatedPlayTime = Duration.zero;

  /// The song whose listen is being timed, and whether that listen was sent as a play: once per listen,
  /// whichever way the song is left (it ends, Next, a pick from the queue, a new queue, a stuck song passed
  /// over), since only some of those paths retire the track.
  Song? _trackedSong;
  bool _trackedScrobbled = false;

  /// The playlist the queue was played from when the tracked listen started: when it is isolated, the server
  /// logs the listen there (PlaybackReporter) and it is not sent as a play.
  String? _trackedSource;

  /// The time played since the song was tracked: the intervals banked at each pause, plus the one running.
  Duration get _trackedHeard =>
      _songAccumulatedPlayTime +
      (_songPlaybackStartTime != null
          ? DateTime.now().difference(_songPlaybackStartTime!)
          : Duration.zero);

  bool _heardEnough(Song song) {
    final played = _trackedHeard;
    final duration = _currentSong?.id == song.id && _duration > Duration.zero
        ? _duration
        : (song.duration != null
            ? Duration(seconds: song.duration!)
            : Duration.zero);
    if (duration <= Duration.zero) return played.inSeconds >= 30;
    return played.inSeconds >= 240 ||
        played.inMilliseconds >= duration.inMilliseconds ~/ 2;
  }

  /// Sends the tracked listen as a play if it was heard long enough and is not sent yet.
  void _scrobbleTrackedListen() {
    final song = _trackedSong;
    if (song == null || song.isLocal == true || _trackedScrobbled) return;
    if (isolatedOrNull(_trackedSource) != null) return;
    if (!_heardEnough(song)) {
      debugPrint(
          '[Player] Skipped scrobble for "${song.title}" (not played long enough)');
      return;
    }
    _trackedScrobbled = true;
    _subsonicService.scrobble(song.id, submission: true).catchError((e) {
      _offlineService.queueScrobble(song.id, submission: true);
    });
  }

  /// The song tracking last moved away from: how long it was heard, and whether leaving it says nothing about
  /// the song ([unjudged]). The playback reporter reads this to judge the listen, since by the time it hears of
  /// the change the player tracks the next song, and the position stream does not notify listeners.
  ({String id, Duration heard, bool unjudged})? _lastLeft;
  ({String id, Duration heard, bool unjudged})? get lastLeft => _lastLeft;

  /// Set for [_lastLeft] by a move away that is no verdict on the song left: Back (to hear an earlier song
  /// again), and moving past a song that never started playing.
  bool _leavingUnjudged = false;

  /// Starts timing a listen to [song], [heard] already heard. The listen it replaces is handed on when the
  /// song changes, or when the same song plays [again] (repeat one starting it over); with [judge] false it
  /// is handed on unjudged and not counted as a play.
  void _resetScrobbleTracking(Song song,
      {bool again = false,
      Duration heard = Duration.zero,
      bool judge = true}) {
    final left = _trackedSong;
    if (left != null && (again || left.id != song.id)) {
      if (judge) _scrobbleTrackedListen();
      _lastLeft = (
        id: left.id,
        heard: _trackedHeard,
        unjudged: _leavingUnjudged || !judge,
      );
    }
    _leavingUnjudged = false;
    _songPlaybackStartTime = _isPlaying ? DateTime.now() : null;
    _songAccumulatedPlayTime = heard;
    _trackedSong = song;
    _trackedSource = _queueSource;
    _trackedScrobbled = false;
  }

  SharedPreferences? _prefs;
  Timer? _persistDebounceTimer;
  static const String _keyQueue = 'persistent_queue';
  static const String _keyQueueIndex = 'persistent_queue_index';
  static const String _keyQueueSongId = 'persistent_queue_song_id';
  static const String _keyQueuePosition = 'persistent_queue_position_ms';
  static const String _keyQueueRefill = 'persistent_queue_refill';
  static const String _keyQueueMix = 'persistent_queue_mix';
  static const String _keyQueueReasons = 'persistent_queue_reasons';
  static const String _keyQueuePlaylist = 'persistent_queue_playlist';

  late final PlayQueueSync _queueSync = PlayQueueSync(_subsonicService);
  Timer? _queueSyncTimer;

  Timer? _stallTimer;
  Duration? _stallPosition;
  int _stallTicks = 0;

  /// Whether the player is waiting for the stream (loading or buffering), as its state stream last said.
  bool _buffering = false;

  @visibleForTesting
  set debugBuffering(bool buffering) => _buffering = buffering;
  String? _startStallSongId;
  int _startStallTicks = 0;
  int _startStallReloads = 0;
  String? _midStallSongId;
  Duration? _midStallPosition;
  int _midStallTicks = 0;
  int _midStallReloads = 0;

  final bool _reactivatingSession = false;

  Timer? _sleepTimer;
  DateTime? _sleepTimerEnd;
  bool _sleepTimerEndCurrentSong = false;
  bool _sleepTimerFadeOut = false;
  int _sleepTimerFadeDurationSeconds = 30;
  Timer? _sleepTimerFadeTimer;
  Timer? _sleepTimerFadePeriodicTimer;
  Timer? _jukeboxPollTimer;

  final FadeSettingsService _fadeSettingsService = FadeSettingsService();
  Timer? _fadeTimer;
  bool _isFading = false;

  final JukeboxService _jukeboxService;
  final TranscodingService _transcodingService;

  double _playbackSpeed = 1.0;
  double _pitch = 1.0;
  bool _pitchCorrection = true;

  VoidCallback? onMilestone50Triggered;

  PlayerProvider(
    this._subsonicService,
    StorageService storageService,
    this._castService,
    this._upnpService,
    this._audioHandler,
    this._jukeboxService,
    this._transcodingService,
  ) {
    _storageService = storageService;
    _discordRpcService = DiscordRpcService(storageService);
    _castService.addListener(_onCastStateChanged);
    _upnpService.addListener(_onUpnpStateChanged);
    _upnpService.onRendererLost = _onUpnpRendererLost;
    _jukeboxService.addListener(_onJukeboxEnabledChanged);
    _subsonicService.route.addListener(_onRouteChanged);

    _initializePlayer();
    _onJukeboxEnabledChanged();
    try {
      _initializeSystemServices();
    } catch (_) {}
    _initializeAutoDj();
    _wireAudioHandlerCallbacks();

    if (!kIsWeb &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      try {
        _discordRpcService.initialize();
      } catch (_) {}
      try {
        loadDiscordRpcStateStyle();
      } catch (_) {}
    }

    _queueRestored = _restoreQueueState();

    // The local save also bounds what a crash or a killed process loses to one tick.
    _queueSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_isPlaying) {
        _markQueueChanged();
        unawaited(_saveQueueStateImmediate());
      }
      unawaited(_queueSync.flush());
    });

    _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      checkForStallAtEnd();
      checkForStallAtStart();
      checkForStallMidSong();
    });

    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      debugPrint(
          '[Player] App lifecycle state: $state - saving queue state immediately');
      _saveQueueStateImmediate();
      unawaited(_queueSync.flush());
    } else if (state == AppLifecycleState.resumed && !_isPlaying) {
      unawaited(adoptRemoteQueue());
    }
  }

  /// Completes once the queue saved by the previous session is back.
  late final Future<void> _queueRestored;
  Future<void> get queueRestored => _queueRestored;

  /// Completes once OfflineService knows which songs are downloaded. Until
  /// then a downloaded track would be streamed instead of played from disk.
  late final Future<void> _offlineIndexed;

  Future<void> _serverConfigLoaded = Future<void>.value();

  /// Media commands that start the app also wait for [loaded], so a restored
  /// streamed track has a server to stream from. main() passes
  /// [AuthProvider.savedConfigLoaded]; without it nothing extra is awaited.
  void setServerConfigLoaded(Future<void> loaded) =>
      _serverConfigLoaded = loaded;

  /// Runs a media-session command only once the saved queue is restored, the
  /// saved server config is loaded and the downloaded songs are indexed.
  ///
  /// A media button can be what starts the app: a car head unit or a watch
  /// pressing play while Musly is not running makes Android start the process
  /// to deliver it, and the press arrives as soon as these callbacks are wired.
  /// Run before the restore finishes, play() finds no current song; before the
  /// server config is loaded, a streamed track fails with "Server not
  /// configured"; before the offline index, a downloaded track is streamed.
  /// Commands held here start in the order they arrived. As with any two
  /// commands, they are not serialised once running: play() awaits playback
  /// itself, so chaining a later pause behind it would never let it run.
  Future<void> Function() _afterStartup(Future<void> Function() command) =>
      () async {
        await _startupLoaded();
        await command();
      };

  Future<void> _startupLoaded() async {
    await _queueRestored;
    await _serverConfigLoaded;
    await _offlineIndexed;
  }

  /// Closing a desktop window quits without any lifecycle change, so the position is saved here, locally
  /// and to the server, before the exit goes ahead. The push is bounded: an unreachable server must not
  /// hold the window open.
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (_isPlaying) _markQueueChanged();
    await _saveQueueStateImmediate();
    await _queueSync
        .flush()
        .timeout(const Duration(seconds: 2), onTimeout: () {});
    return AppExitResponse.exit;
  }

  void _wireAudioHandlerCallbacks() {
    _audioHandler.onPlay = _afterStartup(play);
    _audioHandler.onPause = _afterStartup(pause);
    _audioHandler.onStop = _afterStartup(stop);
    _audioHandler.onSkipNext = _afterStartup(skipNext);
    _audioHandler.onSkipPrevious = _afterStartup(skipPrevious);
    _audioHandler.onSeekTo = (position) async {
      await _startupLoaded();
      await seek(position);
    };
    _audioHandler.onTogglePlayPause = _afterStartup(togglePlayPause);
    _audioHandler.onSetRemoteVolume = _onRemoteVolumeChange;
    _audioHandler.onIdleTimeout = _onIdleTimeout;
    _audioHandler.onSetRepeatMode = (mode) {
      switch (mode) {
        case AudioServiceRepeatMode.none:
          setRepeatMode(RepeatMode.off);
          break;
        case AudioServiceRepeatMode.one:
          setRepeatMode(RepeatMode.one);
          break;
        case AudioServiceRepeatMode.all:
        case AudioServiceRepeatMode.group:
          setRepeatMode(RepeatMode.all);
          break;
      }
    };
    _audioHandler.onSetShuffleMode = (mode) {
      final enabled = mode != AudioServiceShuffleMode.none;
      toggleShuffle(forceValue: enabled);
    };
  }

  /// Playback has been stopped long enough that the Android wake lock is about
  /// to be released, after which nothing keeps a DLNA poll alive in the
  /// background. Stop polling but stay on the renderer: the media session
  /// stays remote, so the system volume slider still drives the speaker and
  /// the next play resumes there, through [_resumeIdleRenderer].
  Future<void> _onIdleTimeout() async {
    if (_upnpService.isConnected) _upnpService.suspendPolling();
  }

  /// How long an idle renderer is retried before it is given up for gone.
  /// Wi-Fi can take a moment to come back after the device has been asleep,
  /// and an unreachable address often fails at once, so this is a time budget
  /// rather than a number of attempts.
  static const _idleRendererPatience = Duration(seconds: 8);

  /// How long, after Play, to wait for an idle renderer to report PLAYING.
  static const _idleResumeConfirm = Duration(seconds: 5);

  Future<void>? _idleResume;

  /// Nothing has watched the renderer since [_onIdleTimeout]. It may have
  /// dropped the track (standby, another controller) or gone away, so look
  /// before sending Play. A second play while one check runs joins it.
  Future<void> _resumeIdleRenderer() => _idleResume ??=
      _checkIdleRenderer().whenComplete(() => _idleResume = null);

  /// Paused, switched renderer, or disconnected while we were asking.
  bool get _idleResumeAbandoned =>
      !_isPlaying || !_upnpService.pollingSuspended;

  Future<void> _checkIdleRenderer() async {
    final sw = Stopwatch()..start();
    UpnpPlaybackState? state;
    while (true) {
      state = await _upnpService.getPlaybackState();
      if (_idleResumeAbandoned) return;
      if (state != null || sw.elapsed >= _idleRendererPatience) break;
      await Future<void>.delayed(const Duration(seconds: 1));
      if (_idleResumeAbandoned) return;
    }

    if (state == null) {
      // Staying paused beats a press meant for the speaker starting the phone.
      debugPrint('UPnP: renderer unreachable after the idle timeout '
          '— staying paused');
      _upnpService.disconnect();
      await _onUpnpRendererLost();
      return;
    }

    final song = _currentSong;
    if (_rendererHasOurTrack(state) || song == null) {
      // The poll stays off until the renderer confirms: a renderer that lost
      // its stream during the pause goes to STOPPED on Play, and the poll would
      // take that for the end of the track and skip to the next song.
      await _upnpService.play(resumePolling: false);
      if (await _idleRendererStartedPlaying() || song == null) return;
    }

    final resumeAt = _position;
    debugPrint('UPnP: renderer dropped our track while idle '
        '(state=${state.transportState}) — reloading at '
        '${resumeAt.inSeconds}s');
    // As on connect: playSong treats the current song as a resume, not a load.
    _currentSong = null;
    await playSong(song, startIndex: _currentIndex, initialPosition: resumeAt);
  }

  /// Still on the track we left it on, or on the one pre-queued after it,
  /// which the poll follows once it resumes.
  bool _rendererHasOurTrack(UpnpPlaybackState state) {
    if (state.transportState == 'STOPPED' ||
        state.transportState == 'NO_MEDIA_PRESENT') {
      return false;
    }
    final uri = state.trackUri;
    if (uri == null || uri.isEmpty || _currentUpnpTrackUrl == null) return true;
    final canonical = UpnpService.canonicalUri(uri);
    return canonical == _currentUpnpTrackUrl || canonical == _nextUpnpTrackUrl;
  }

  /// After Play to an idle renderer, waits for it to report PLAYING and then
  /// resumes the poll. False if it stopped instead, so the song is reloaded.
  Future<bool> _idleRendererStartedPlaying() async {
    final sw = Stopwatch()..start();
    while (sw.elapsed < _idleResumeConfirm) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (_idleResumeAbandoned) return true;
      final state = await _upnpService.getPlaybackState();
      if (_idleResumeAbandoned) return true;
      if (state == null || state.transportState == 'TRANSITIONING') continue;
      if (state.transportState == 'PLAYING') break;
      if (state.transportState == 'STOPPED' ||
          state.transportState == 'NO_MEDIA_PRESENT') {
        return false;
      }
    }
    _upnpService.resumePolling();
    return true;
  }

  void _saveQueueState() {
    _markQueueChanged();
    _persistDebounceTimer?.cancel();
    _persistDebounceTimer = Timer(const Duration(milliseconds: 200), () async {
      await _saveQueueStateImmediate();
    });
  }

  Future<void> _saveQueueStateImmediate() async {
    try {
      _prefs ??= await SharedPreferences.getInstance();
      if (_prefs == null) return;
      final queueJson = _queue.map((s) => s.toJson()).toList();
      await _prefs!.setString(_keyQueue, jsonEncode(queueJson));
      await _prefs!.setInt(_keyQueueIndex, _currentIndex);
      await _prefs!.setString(_keyQueueSongId, _currentSong?.id ?? '');
      await _prefs!.setInt(_keyQueuePosition, _position.inMilliseconds);
      await _prefs!.setString(_keyQueueRefill, _refill.name);
      await _prefs!.setString(_keyQueueMix, _smartMix.name);
      await _prefs!.setString(_keyQueueReasons, jsonEncode(_reasonsJson()));
      if (_queueSource case final source?) {
        await _prefs!.setString(_keyQueuePlaylist, source);
      } else {
        await _prefs!.remove(_keyQueuePlaylist);
      }
      debugPrint(
          'Queue state saved: index $_currentIndex, position $_position');
    } catch (e) {
      debugPrint('Error saving queue state: $e');
    }
  }

  Future<void> _restoreQueueState() async {
    try {
      _prefs ??= await SharedPreferences.getInstance();
      if (_prefs == null) return;

      final queueRaw = _prefs!.getString(_keyQueue);
      if (queueRaw == null || queueRaw.isEmpty) return;

      final queueJson = jsonDecode(queueRaw) as List<dynamic>;
      if (queueJson.isEmpty) return;

      final restoredSongs = queueJson
          .map((j) => Song.fromJson(j as Map<String, dynamic>))
          .where((s) {
        if (s.isLocal && s.path != null) {
          return File(s.path!).existsSync();
        }
        return true;
      }).toList();

      if (restoredSongs.isEmpty) return;

      final savedIndex = _prefs!.getInt(_keyQueueIndex) ?? 0;
      final savedSongId = _prefs!.getString(_keyQueueSongId);
      final savedPositionMs = _prefs!.getInt(_keyQueuePosition) ?? 0;

      var targetIndex = savedIndex.clamp(0, restoredSongs.length - 1);
      // The saved index, while it still holds the saved song (a song can be queued more than once); the song's
      // first place in the queue when local files gone missing shifted the index.
      if (savedSongId != null &&
          savedSongId.isNotEmpty &&
          restoredSongs[targetIndex].id != savedSongId) {
        final idIndex = restoredSongs.indexWhere((s) => s.id == savedSongId);
        if (idIndex != -1) targetIndex = idIndex;
      }

      _queue = restoredSongs;
      _currentIndex = targetIndex;
      _currentSong = restoredSongs[targetIndex];
      _position = Duration(milliseconds: savedPositionMs);
      _refill = _refillNamed(_prefs!.getString(_keyQueueRefill));
      _smartMix = _mixNamed(_prefs!.getString(_keyQueueMix));
      _setQueueSource(_prefs!.getString(_keyQueuePlaylist));
      final reasons = _prefs!.getString(_keyQueueReasons);
      _pickReasons = reasons == null
          ? {}
          : _reasonsFrom(jsonDecode(reasons) as Map<String, dynamic>);
      final songDurationSecs = restoredSongs[targetIndex].duration;
      if (songDurationSecs != null && songDurationSecs > 0) {
        _duration = Duration(seconds: songDurationSecs);
      }
      notifyListeners();
      debugPrint(
          'Restored persistent queue: ${restoredSongs.length} songs, index $targetIndex, position $_position');
    } catch (e) {
      debugPrint('Error restoring queue state: $e');
    }
  }

  /// A loaded source has the previous server address baked into its URLs. While paused it is dropped, so
  /// the next play() rebuilds it for the new route at the same position. While playing it is left alone.
  void _onRouteChanged() {
    if (_isPlaying || _isLoading || _audioPlayer.audioSource == null) return;
    final keep = _position;
    final songId = _currentSong?.id;
    _concatenatingSource = null;
    unawaited(_audioPlayer.stop().then((_) {
      if (_currentSong?.id == songId) _position = keep;
    }, onError: (_) {}));
  }

  /// A damaged file can leave the decoder stuck at the end of a song, still playing but never finishing,
  /// so nothing moves on to the next one. Three checks (a second apart) without progress in the last two
  /// seconds of a song count as its end. Earlier in a song a pause in progress is more likely the network
  /// buffering, and is left alone; so is one at the end while the player says it is buffering: a stuck
  /// decoder reports itself ready, and a stream waiting on a slow network (mobile data) catches up.
  @visibleForTesting
  void checkForStallAtEnd() {
    final nearEnd = _duration > Duration.zero &&
        _duration - _position <= const Duration(seconds: 2);
    if (!_isPlaying ||
        _buffering ||
        _isRenderingRemotely ||
        _isPlayingRadio ||
        !nearEnd ||
        _position != _stallPosition) {
      _stallPosition = _position;
      _stallTicks = 0;
      return;
    }
    if (++_stallTicks < 3) return;
    _stallTicks = 0;
    _stallPosition = null;
    debugPrint(
        '[Player] stuck at the end of "${_currentSong?.title}"; moving on');
    // The stuck decoder leaves the loaded playlist unable to move by index (the next entry never starts), so
    // the queue's source is dropped and the next song loaded afresh, as a pick from the queue would be.
    _concatenatingSource = null;
    if (_repeatMode == RepeatMode.one) {
      _log('stuck at the end of the song: playing it again');
      // Heard to its last seconds: a loop, and so a listen of its own, which the restart's jump to the start
      // (not a position seen going back) would not otherwise make.
      if (_currentSong case final song?) _listenAgain(song);
      unawaited(stop().then((_) => play()));
    } else {
      _log('stuck at the end of the song: moving on');
      unawaited(skipNext());
    }
  }

  /// Checks without progress before a song that has not started is loaded again, and loads before it is
  /// given up: about 40 s, longer than the server takes to restart.
  static const _startStallChecks = 8;
  static const _maxStartReloads = 4;

  /// A song whose stream fails to open (the server restarting, a file gone from the library) leaves the
  /// decoder waiting at the start for good, the player showing it playing at 0:00. After [_startStallChecks]
  /// checks (a second apart) in its first second without progress it is loaded again; after
  /// [_maxStartReloads] loads it is taken as unplayable and the queue moves on. Moving past it is no verdict
  /// on the song, which was never heard.
  @visibleForTesting
  void checkForStallAtStart() {
    final song = _currentSong;
    if (song?.id != _startStallSongId) {
      _startStallSongId = song?.id;
      _startStallTicks = 0;
      _startStallReloads = 0;
    }
    if (song == null ||
        !_isPlaying ||
        _isRenderingRemotely ||
        _isPlayingRadio ||
        _jukeboxService.enabled ||
        _position >= const Duration(seconds: 1)) {
      _startStallTicks = 0;
      if (_position >= const Duration(seconds: 1)) _startStallReloads = 0;
      return;
    }
    if (++_startStallTicks < _startStallChecks) return;
    _startStallTicks = 0;
    // The stuck decoder may hold the loaded playlist too, so the song is loaded afresh rather than by index.
    _concatenatingSource = null;
    if (_startStallReloads++ < _maxStartReloads) {
      debugPrint('[Player] "${song.title}" has not started; loading it again');
      unawaited(stop().then((_) => play(adoptRemote: false)));
      return;
    }
    debugPrint('[Player] "${song.title}" will not play; moving on');
    _leavingUnjudged = true;
    unawaited(skipNext().whenComplete(() {
      if (_currentSong?.id == song.id) _leavingUnjudged = false;
    }));
  }

  /// Checks without progress mid-song before the song is loaded again past the spot, loads before it is left,
  /// and how far past the spot each load starts.
  static const _midStallChecks = 15;
  static const _maxMidReloads = 3;
  static const _midStallJump = Duration(seconds: 3);

  /// A damaged stretch of a file can stop the app's decoder mid-song, the player still showing it playing with
  /// the position frozen (mpv on its own plays on past the same damage). After [_midStallChecks] checks (a
  /// second apart) without progress, longer than a slow network's buffering, the song is loaded again
  /// [_midStallJump] past where it stopped; after [_maxMidReloads] such loads it is left, with no verdict on a
  /// song the user did not choose to leave. The first second and the last two are the other checks'.
  @visibleForTesting
  void checkForStallMidSong() {
    final song = _currentSong;
    if (song?.id != _midStallSongId) {
      _midStallSongId = song?.id;
      _midStallTicks = 0;
      _midStallReloads = 0;
    }
    final midSong = _position >= const Duration(seconds: 1) &&
        (_duration <= Duration.zero ||
            _duration - _position > const Duration(seconds: 2));
    if (song == null ||
        !_isPlaying ||
        _isRenderingRemotely ||
        _isPlayingRadio ||
        _jukeboxService.enabled ||
        !midSong ||
        _position != _midStallPosition) {
      _midStallPosition = _position;
      _midStallTicks = 0;
      return;
    }
    if (++_midStallTicks < _midStallChecks) return;
    _midStallTicks = 0;
    // The stuck decoder may hold the loaded playlist too, so the song is loaded afresh rather than by index.
    _concatenatingSource = null;
    if (_midStallReloads++ < _maxMidReloads) {
      final resumeAt = _position + _midStallJump;
      debugPrint(
          '[Player] "${song.title}" stuck at $_position; loading it again from $resumeAt');
      _position = resumeAt;
      _midStallPosition = resumeAt;
      // Stopped without stop(), which resets the position: play() then loads the song from resumeAt.
      unawaited(_audioPlayer.stop().then((_) {
        if (_currentSong?.id != song.id) return null;
        _position = resumeAt;
        return play(adoptRemote: false);
      }, onError: (_) {}));
      return;
    }
    debugPrint('[Player] "${song.title}" keeps stopping; moving on');
    _leavingUnjudged = true;
    unawaited(skipNext().whenComplete(() {
      if (_currentSong?.id == song.id) _leavingUnjudged = false;
    }));
  }

  /// Tests have no audio backend, so a gapless queue's source can only be put in place, and a replacement
  /// seen, this way.
  @visibleForTesting
  ConcatenatingAudioSource? get debugGaplessSource => _concatenatingSource;

  @visibleForTesting
  set debugGaplessSource(ConcatenatingAudioSource? source) =>
      _concatenatingSource = source;

  /// Tests have no audio backend, so nothing else can put the player in the playing state.
  @visibleForTesting
  void debugSetPlaying(bool playing) => _isPlaying = playing;

  void _markQueueChanged() {
    if (_isPlayingRadio || _jukeboxService.enabled) return;
    _queueSync.markChanged(_queue, _currentIndex, _position, state: {
      'shuffle': _shuffleEnabled,
      'repeat': _repeatMode.name,
      'refill': _refill.name,
      'mix': _smartMix.name,
      'playlist': _queueSource,
      'taste': _smartShuffleTaste,
      'exclusive': _exclusiveLiked,
      'reasons': _reasonsJson(budget: _syncedReasonsBytes),
    });
  }

  /// The JSON the pick reasons sent with the queue may take. The server refuses a queue whose state is over
  /// 64 KiB, the queue itself with it; a Smart Shuffle queue gains reasons with every refill.
  static const _syncedReasonsBytes = 48 * 1024;

  /// The pick reasons of the queue's songs, as saved. Within [budget] bytes of JSON, the current and upcoming
  /// songs' come first, then those played most recently; the oldest are left out.
  Map<String, Object?> _reasonsJson({int? budget}) {
    if (budget == null) {
      return _pickReasons.map((id, reason) => MapEntry(id, reason.toJson()));
    }
    final from = _currentIndex.clamp(0, _queue.length);
    final out = <String, Object?>{};
    var size = 2;
    for (final song in [
      ..._queue.skip(from),
      ..._queue.take(from).toList().reversed
    ]) {
      final reason = _pickReasons[song.id];
      if (reason == null || out.containsKey(song.id)) continue;
      final json = reason.toJson();
      final bytes = utf8.encode(jsonEncode(song.id)).length +
          utf8.encode(jsonEncode(json)).length +
          2;
      if (size + bytes > budget) break;
      out[song.id] = json;
      size += bytes;
    }
    return out;
  }

  /// A saved refill mode; one this build does not know is reported, and the queue does not refill.
  static QueueRefill _refillNamed(String? name) {
    if (name == null) return QueueRefill.none;
    final refill = QueueRefill.values.asNameMap()[name];
    if (refill == null) {
      debugPrint(
          'Saved queue refill "$name" is unknown; the queue will not refill');
    }
    return refill ?? QueueRefill.none;
  }

  /// Saved pick reasons. One that cannot be read is left out, with its song shown without one.
  static Map<String, PickReason> _reasonsFrom(Map<String, dynamic> json) {
    final reasons = <String, PickReason>{};
    json.forEach((id, reason) {
      try {
        reasons[id] = PickReason.fromJson(reason as Map<String, dynamic>);
      } catch (e) {
        debugPrint('Saved pick reason for $id unreadable: $e');
      }
    });
    return reasons;
  }

  /// Adopts another device's queue once at start-up, after this device's own saved queue is restored (the
  /// restore would otherwise overwrite it): a fresh start shows where the other device is.
  Future<void> adoptRemoteQueueAtStart() async {
    await _queueRestored;
    await adoptRemoteQueue();
  }

  /// Adopts the play queue another device left on the server, so pressing play here continues where
  /// that device stopped. [PlayQueueSync.takeForeign] decides whether there is one to adopt.
  /// [forPlay]: asked by [play], which has already marked the player playing.
  Future<bool> adoptRemoteQueue({bool forPlay = false}) async {
    if (_jukeboxService.enabled ||
        _isRenderingRemotely ||
        _isPlayingRadio ||
        _offlineService.isOfflineMode) {
      return false;
    }
    final remote = await _queueSync
        .takeForeign()
        .timeout(const Duration(seconds: 2), onTimeout: () => null);
    // The user may have acted while the server was asked: a pick, a load or any change of their own
    // wins over the other device's queue.
    if (remote == null ||
        (_isPlaying && !forPlay) ||
        _isLoading ||
        _queueSync.hasUnsentChange) {
      return false;
    }

    // Left the way a launch restore leaves it: no source, so play() loads the track at _position.
    // Stopped first, so the stop's own position report cannot land on the adopted position.
    try {
      await _audioPlayer.stop();
    } catch (_) {}
    _queue = remote.songs;
    // Played as the saving device played it. A queue saved without state (the web UI, an older Musly) has no
    // refill or reasons, and leaves this device's shuffle and repeat settings as they were.
    final state = remote.state;
    _refill = _refillNamed(state?['refill'] as String?);
    _smartMix = _mixNamed(state?['mix'] as String?);
    _setQueueSource(state?['playlist'] as String?);
    if (state?['taste'] case final num taste) {
      _smartShuffleTaste = taste.toDouble().clamp(0.0, 1.0);
      unawaited(_storageService.saveSmartShuffleTaste(_smartShuffleTaste));
    }
    if (state?['exclusive'] case final bool exclusive) {
      _exclusiveLiked = exclusive;
      unawaited(_storageService.saveExclusiveLiked(exclusive));
    }
    _pickReasons =
        _reasonsFrom(state?['reasons'] as Map<String, dynamic>? ?? const {});
    if (state?['shuffle'] case final bool shuffle) {
      _shuffleEnabled = shuffle;
      _shuffleHistory.clear();
      _storageService.saveShuffleMode(shuffle);
    }
    if (RepeatMode.values.asNameMap()[state?['repeat']] case final repeat?) {
      _repeatMode = repeat;
      _applyRepeatModeToAudioPlayer();
      _storageService.saveRepeatMode(repeat.index);
    }
    _currentIndex = remote.currentIndex;
    _currentSong = remote.songs[remote.currentIndex];
    _position = remote.position;
    final seconds = _currentSong!.duration;
    _duration = seconds != null && seconds > 0
        ? Duration(seconds: seconds)
        : Duration.zero;
    _concatenatingSource = null;
    // The other device judges what was played; this one takes its song as heard up to its position, and
    // records nothing for the song it leaves.
    _resetScrobbleTracking(_currentSong!, heard: remote.position, judge: false);
    await _saveQueueStateImmediate();
    await _queueSync.adopted(remote);
    notifyListeners();
    _updateAllServices();
    return true;
  }

  void _clearPersistedQueue() {
    _persistDebounceTimer?.cancel();
    try {
      SharedPreferences.getInstance().then((p) {
        p.remove(_keyQueue);
        p.remove(_keyQueueIndex);
        p.remove(_keyQueueSongId);
      });
    } catch (_) {}
  }

  void _onJukeboxEnabledChanged() {
    if (_jukeboxService.enabled) {
      _startJukeboxPolling();
    } else {
      _stopJukeboxPolling();
    }
  }

  void _startJukeboxPolling() {
    _stopJukeboxPolling();
    _jukeboxPollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _pollJukebox();
    });
    _pollJukebox();
  }

  void _stopJukeboxPolling() {
    _jukeboxPollTimer?.cancel();
    _jukeboxPollTimer = null;
  }

  Future<void> _pollJukebox() async {
    if (!_jukeboxService.enabled) return;
    try {
      await _jukeboxService.refresh(_subsonicService);
      _syncFromJukeboxStatus();
    } catch (e) {
      debugPrint('Jukebox poll error: $e');
    }
  }

  void _syncFromJukeboxStatus() {
    if (!_jukeboxService.enabled) return;
    final status = _jukeboxService.status;
    final song = status.currentSong;

    bool changed = false;
    if (song != null && song.id != _currentSong?.id) {
      _currentSong = song;
      _resolvedArtworkUrl = null;
      changed = true;
    }
    if (_isPlaying != status.playing) {
      _isPlaying = status.playing;
      changed = true;
    }
    if (_position != status.position) {
      _position = status.position;
      changed = true;
    }
    if (status.playlist.isNotEmpty && !identical(_queue, status.playlist)) {
      _queue = List.from(status.playlist);
      changed = true;
    }
    final clampedIndex = status.currentIndex.clamp(
      0,
      (_queue.length - 1).clamp(0, double.maxFinite.toInt()),
    );
    if (_currentIndex != clampedIndex) {
      _currentIndex = clampedIndex;
      changed = true;
    }
    if (changed) {
      notifyListeners();
      _updateAllServices();
      _updateAndroidAuto();
    }
  }

  SongScores? _songScores;

  /// The song scores the car and the kids' mix are filtered by.
  void setSongScores(SongScores scores) => _songScores = scores;

  IsolatedPlaylists? _isolated;

  /// The isolated playlists, whose songs count only within them when played from them.
  void setIsolatedPlaylists(IsolatedPlaylists isolated) {
    _isolated = isolated;
    isolated.addListener(_onIsolatedChanged);
  }

  /// The list arrives after a restored queue: its playlist's record is fetched once the playlist shows isolated.
  void _onIsolatedChanged() {
    if (isolatedPlaylist case final playlist?
        when !_isolated!.hasRecord(playlist)) {
      unawaited(_isolated!.refreshRecord(playlist));
    }
    notifyListeners();
  }

  /// The playlist the queue was played from (playSong's fromPlaylist), if any.
  String? _queueSource;
  String? get queueSource => _queueSource;

  /// [playlistId] when it is an isolated playlist now, else null.
  String? isolatedOrNull(String? playlistId) =>
      playlistId != null && (_isolated?.isIsolated(playlistId) ?? false)
          ? playlistId
          : null;

  /// The isolated playlist the queue plays from: the hearts like within it, and Smart Shuffle picks from it.
  String? get isolatedPlaylist => isolatedOrNull(_queueSource);

  /// Whether the current song is liked where it plays: within the isolated playlist the queue plays from, or
  /// starred.
  bool get currentLiked {
    final song = currentSong;
    if (song == null) return false;
    final playlist = isolatedPlaylist;
    if (playlist != null) return _isolated!.isLiked(playlist, song.id);
    return song.starred == true;
  }

  /// Kept out of Smart Shuffle and song radio outside its playlist: a song of an isolated playlist, unless the
  /// user starred it.
  bool _heldForItsPlaylist(Song song) =>
      song.starred != true && (_isolated?.holdsSong(song.id) ?? false);

  /// Sets the playlist the queue plays from, and fetches the record within it when it is isolated, for the
  /// hearts.
  void _setQueueSource(String? playlistId) {
    _queueSource = playlistId;
    if (isolatedOrNull(playlistId) case final playlist?) {
      unawaited(_isolated!.refreshRecord(playlist));
    }
  }

  List<String> _contexts = const [];

  /// The user's contexts on now (LikeHere reads them from the server). The car starting re-picks a running
  /// Smart Shuffle's upcoming songs, so none of those picked before it plays while driving.
  void setActiveContexts(List<String> contexts) {
    final carStarts = contexts.contains('car') && !_contexts.contains('car');
    _contexts = List.of(contexts);
    if (carStarts && isSmartShuffle) unawaited(smartShuffle());
  }

  void setLibraryProvider(LibraryProvider libraryProvider) {
    _libraryProvider = libraryProvider;
    libraryProvider.onSongsUpdated = takeLibraryTags;
  }

  void setRecommendationService(RecommendationService recommendationService) {
    _recommendationService = recommendationService;
    _autoDjService.setServices(_subsonicService, recommendationService);
  }

  AutoDjService get autoDjService => _autoDjService;

  Future<void> _initializeAutoDj() async {
    await _autoDjService.initialize();
    _autoDjService.setServices(_subsonicService, _recommendationService);
  }

  Future<void> _initializeSystemServices() async {
    await _windowsService.initialize();
    _windowsService.onPlay = play;
    _windowsService.onPause = pause;
    _windowsService.onStop = stop;
    _windowsService.onSkipNext = skipNext;
    _windowsService.onSkipPrevious = skipPrevious;
    _windowsService.onSeekTo = seek;
  }

  @override
  List<Song> get randomSongs => _libraryProvider?.randomSongs ?? [];

  @override
  Future<void> shuffleLibrary() async {
    final songs = _libraryProvider?.cachedAllSongs ?? [];
    if (songs.isEmpty) {
      final randomSongList = _libraryProvider?.randomSongs ?? [];
      if (randomSongList.isNotEmpty) {
        final shuffled = List<Song>.from(randomSongList)..shuffle();
        await playSong(shuffled.first, playlist: shuffled, startIndex: 0);
      }
      return;
    }
    final shuffled = List<Song>.from(songs)..shuffle();
    await playSong(shuffled.first, playlist: shuffled, startIndex: 0);
  }

  @override
  Future<void> toggleStar(Song song) async {
    final lib = _libraryProvider;
    if (lib == null) return;
    try {
      if (song.starred == true) {
        await lib.unstar(songId: song.id);
      } else {
        await lib.star(songId: song.id);
      }
    } catch (e) {
      debugPrint('[Player] toggleStar error: $e');
    }
  }

  String? _resolveInitialArtworkUrl(Song? song) {
    if (song == null) return null;
    if (song.isLocal) {
      return Uri.file(song.coverArt ?? song.path ?? '').toString();
    }
    if (_resolvedArtworkUrl != null && _currentSong?.id == song.id) {
      return _resolvedArtworkUrl;
    }
    if (song.coverArt != null && song.coverArt!.isNotEmpty) {
      if (song.coverArt!.startsWith('/') ||
          (song.coverArt!.length > 2 && song.coverArt![1] == ':')) {
        return Uri.file(song.coverArt!).toString();
      }
      return _subsonicService.getCoverArtUrl(song.coverArt, size: 800);
    }
    return _subsonicService.getCoverArtUrl(song.id, size: 800);
  }

  String? _resolveArtworkUrl() {
    if (_currentSong == null) return null;
    if (_currentSong!.isLocal) {
      return Uri.file(_currentSong!.coverArt ?? _currentSong!.path ?? '')
          .toString();
    }
    if (_resolvedArtworkUrl != null && _resolvedArtworkUrl!.isNotEmpty) {
      return _resolvedArtworkUrl;
    }
    return _resolveInitialArtworkUrl(_currentSong);
  }

  Future<void> _refreshArtworkUrl() async {
    final song = _currentSong;
    if (song == null) {
      _resolvedArtworkUrl = null;
      return;
    }
    if (song.isLocal) {
      // Guard the cache write, not just the notify. Every other branch below
      // checks the song is still current before writing _resolvedArtworkUrl;
      // this one did not, so a slow call that resolved after the track had
      // already changed could stamp the outgoing song's cover over the
      // incoming one's. That is reachable now that the UPnP auto-advance path
      // no longer awaits the transition.
      if (_currentSong?.id == song.id) {
        _resolvedArtworkUrl =
            Uri.file(song.coverArt ?? song.path ?? '').toString();
        _updateAndroidAuto();
        _updateAllServices();
      }
      return;
    }

    await _offlineService.initialize();

    final localPath = _offlineService.getLocalCoverArtPath(song.id);
    if (localPath != null && File(localPath).existsSync()) {
      _resolvedArtworkUrl = Uri.file(localPath).toString();
      if (_currentSong?.id == song.id) {
        _updateAndroidAuto();
        _updateAllServices();
      }
      return;
    }

    final coverArtId = song.coverArt ?? song.id;

    for (final sz in [1200, 800, 600, 400, 300, 200]) {
      for (final key in [
        '${coverArtId}_natural_$sz',
        '${coverArtId}_$sz',
        '${song.coverArt}_$sz',
        '${song.coverArt}_natural_$sz',
        coverArtId,
      ]) {
        try {
          final fileInfo = await DefaultCacheManager().getFileFromCache(key);
          if (fileInfo != null && fileInfo.file.existsSync()) {
            if (_currentSong?.id == song.id) {
              _resolvedArtworkUrl = Uri.file(fileInfo.file.path).toString();
              _updateAndroidAuto();
              _updateAllServices();
            }
            return;
          }
        } catch (_) {}
      }
    }

    final serverUrl = _subsonicService.getCoverArtUrl(coverArtId, size: 800);

    if (!_offlineService.isOfflineMode && serverUrl.isNotEmpty) {
      _resolvedArtworkUrl = serverUrl;
      if (_currentSong?.id == song.id) {
        _updateAndroidAuto();
        _updateAllServices();
      }

      try {
        final cacheKey = coverArtId.startsWith('http')
            ? 'yt_thumb_${coverArtId.split('=').first.hashCode}_800'
            : '${coverArtId}_800';
        final fileInfo =
            await DefaultCacheManager().downloadFile(serverUrl, key: cacheKey);
        if (_currentSong?.id == song.id && fileInfo.file.existsSync()) {
          _resolvedArtworkUrl = Uri.file(fileInfo.file.path).toString();
          _updateAndroidAuto();
          _updateAllServices();
        }
      } catch (_) {}
    }
  }

  void _updateAndroidAuto() {
    if (_currentSong == null) return;

    final artworkUrl = _resolveArtworkUrl();

    final effectiveDuration = _duration.inMilliseconds > 0
        ? _duration
        : Duration(seconds: _currentSong!.duration ?? 0);

    _audioHandler.updateNowPlaying(
      id: _currentSong!.id,
      title: _currentSong!.title,
      artist: _currentSong!.artist,
      album: _currentSong!.album,
      artworkUrl: artworkUrl,
      duration: effectiveDuration,
    );

    if (_isRenderingRemotely || _jukeboxService.enabled) {
      _audioHandler.updateRemotePlaybackState(
        playing: _isPlaying,
        position: _position,
      );
    }

    _updateDiscordRpc();
    _updateAllServices();
    _audioHandler.notifyAutoChildrenChanged([
      MuslyAudioHandler.mediaIdQueue,
      AudioService.browsableRootId,
    ]);
  }

  void _updateAllServices() {
    if (_currentSong == null) return;

    final artworkUrl = _resolveArtworkUrl();

    final effectiveDuration = _duration.inMilliseconds > 0
        ? _duration
        : Duration(seconds: _currentSong!.duration ?? 0);

    _windowsService.updatePlaybackState(
      song: _currentSong!,
      artworkUrl: artworkUrl,
      duration: effectiveDuration,
      position: _position,
      isPlaying: _isPlaying,
    );
    _updateDiscordRpc();
  }

  @override
  List<Song> get queue => _queue;
  @override
  int get currentIndex => _currentIndex;
  @override
  bool get isPlaying => _isPlaying;
  bool get isLoading => _isLoading;

  bool get isRemotePlayback => _isRenderingRemotely;
  bool get shuffleEnabled => _shuffleEnabled;
  bool get gaplessEnabled => _gaplessEnabled;
  RepeatMode get repeatMode => _repeatMode;
  Duration get position => _position;
  Duration get duration => _duration;
  @override
  Song? get currentSong => _currentSong;
  bool get hasNext =>
      _queue.isNotEmpty &&
      (_currentIndex < _queue.length - 1 ||
          _repeatMode == RepeatMode.all ||
          (_shuffleEnabled && _queue.length > 1));
  bool get hasPrevious =>
      _queue.isNotEmpty &&
      (_currentIndex > 0 ||
          _repeatMode == RepeatMode.all ||
          (_shuffleEnabled && _shuffleHistory.isNotEmpty));
  double get volume => _volume;

  RadioStation? get currentRadioStation => _currentRadioStation;
  bool get isPlayingRadio => _isPlayingRadio;

  final _positionController = StreamController<Duration>.broadcast();
  Stream<Duration> get positionStream => _positionController.stream;

  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<int?>? _currentIndexSub;

  ConcatenatingAudioSource? _concatenatingSource;

  Timer? _windowsPositionTimer;
  Duration? _lastPolledPosition;

  String? _lastPreloadedSongId;

  void _checkAndPreloadNextSong(Duration position) {
    if (_queue.isEmpty || _currentSong == null || _isRenderingRemotely) return;
    final totalSeconds = _duration.inSeconds > 0
        ? _duration.inSeconds
        : (_currentSong?.duration ?? 0);
    if (totalSeconds <= 5) return;

    final secondsRemaining = totalSeconds - position.inSeconds;
    final progressRatio = position.inSeconds / totalSeconds;

    final shouldPreload = (secondsRemaining <= 25 && secondsRemaining > 0) ||
        (progressRatio >= 0.75 && position.inSeconds >= 5);

    if (!shouldPreload) return;

    final nextSong = _getNextSongToPreload();
    if (nextSong == null ||
        nextSong.id == _lastPreloadedSongId ||
        nextSong.id == _currentSong?.id) {
      return;
    }

    _lastPreloadedSongId = nextSong.id;
    _preloadSong(nextSong);
  }

  Song? _getNextSongToPreload() {
    if (_queue.isEmpty || _currentIndex < 0) return null;
    if (_repeatMode == RepeatMode.one) return _currentSong;
    if (_shuffleEnabled && _queue.length > 1) {
      for (int i = 0; i < _queue.length; i++) {
        if (i != _currentIndex) return _queue[i];
      }
    }
    if (_currentIndex < _queue.length - 1) {
      return _queue[_currentIndex + 1];
    }
    if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      return _queue[0];
    }
    return null;
  }

  Future<void> _preloadSong(Song nextSong) async {
    debugPrint(
      '[Player Preload] âš¡ Pre-buffering next song: "${nextSong.title}" (${nextSong.id})',
    );

    if (nextSong.isLocal != true) {
      final cleanId = nextSong.id.replaceFirst('ytmusic://', '');
      if (_subsonicService.isYoutube ||
          nextSong.id.startsWith('ytmusic://') ||
          nextSong.id.length == 11) {
        unawaited(
          YtDlpService().resolveStreamInfo(cleanId).catchError((e) {
            debugPrint(
                '[Player Preload] YtDlp pre-resolve error (harmless): $e');
            return YtStreamInfo(url: '', headers: {});
          }),
        );
      } else {
        unawaited(
          _subsonicService.resolveStreamUrlAsync(nextSong).catchError((e) {
            debugPrint(
                '[Player Preload] Subsonic pre-resolve error (harmless): $e');
            return '';
          }),
        );
      }
    }

    if (nextSong.coverArt != null && nextSong.coverArt!.isNotEmpty) {
      final coverUrl =
          _subsonicService.getCoverArtUrl(nextSong.coverArt, size: 800);
      if (coverUrl.isNotEmpty) {
        try {
          final provider = CachedNetworkImageProvider(coverUrl);
          provider.resolve(ImageConfiguration.empty).addListener(
                ImageStreamListener(
                  (info, sync) {},
                  onError: (dynamic error, StackTrace? stackTrace) {},
                ),
              );
          DefaultCacheManager()
              .downloadFile(coverUrl, key: '${nextSong.coverArt}_800')
              .catchError((_) => null as dynamic);
        } catch (_) {}
      }
    }

    _checkAndRefillAutoQueue().catchError((_) {});
  }

  double get progress {
    if (_duration.inMilliseconds == 0) {
      if (_currentSong?.duration != null && _currentSong!.duration! > 0) {
        return (_position.inSeconds / _currentSong!.duration!).clamp(0.0, 1.0);
      }
      return 0.0;
    }
    final val = _position.inMilliseconds / _duration.inMilliseconds;
    if (val.isNaN || val.isInfinite) return 0.0;
    return val.clamp(0.0, 1.0);
  }

  double get playbackSpeed => _playbackSpeed;

  double get pitch => _pitch;

  bool get pitchCorrection => _pitchCorrection;

  Future<void> setPlaybackSpeed(double speed) async {
    _playbackSpeed = speed.clamp(0.25, 4.0);

    final targetPitch = _pitchCorrection ? 1.0 : _playbackSpeed;
    _pitch = targetPitch.clamp(0.5, 2.0);

    await _audioPlayer.setSpeed(_playbackSpeed);
    try {
      await _audioPlayer.setPitch(_pitch);
    } catch (e) {
      debugPrint('[PlayerProvider] setPitch error: $e');
    }

    try {
      await _audioHandler.setPlaybackParameters(
        _playbackSpeed,
        _pitch,
      );
    } catch (_) {}

    notifyListeners();
  }

  Future<void> setPitch(double pitch) async {
    _pitch = pitch.clamp(0.5, 2.0);

    try {
      await _audioPlayer.setPitch(_pitch);
    } catch (e) {
      debugPrint('[PlayerProvider] setPitch error: $e');
    }

    try {
      await _audioHandler.setPlaybackParameters(
        _playbackSpeed,
        _pitch,
      );
    } catch (_) {}

    notifyListeners();
  }

  Future<void> togglePitchCorrection() async {
    _pitchCorrection = !_pitchCorrection;
    final targetPitch = _pitchCorrection ? 1.0 : _playbackSpeed;
    _pitch = targetPitch.clamp(0.5, 2.0);

    try {
      await _audioPlayer.setPitch(_pitch);
    } catch (e) {
      debugPrint('[PlayerProvider] setPitch error: $e');
    }

    try {
      await _audioHandler.setPlaybackParameters(
        _playbackSpeed,
        _pitch,
      );
    } catch (_) {}

    notifyListeners();
  }

  bool get hasSleepTimer => _sleepTimer != null;
  bool get sleepTimerEndCurrentSong => _sleepTimerEndCurrentSong;
  bool get sleepTimerFadeOut => _sleepTimerFadeOut;
  int get sleepTimerFadeDurationSeconds => _sleepTimerFadeDurationSeconds;

  Duration? get sleepTimerRemaining {
    if (_sleepTimerEnd == null) return null;
    final remaining = _sleepTimerEnd!.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void setSleepTimer(
    Duration duration, {
    bool endCurrentSong = false,
    bool fadeOut = false,
    int fadeDurationSeconds = 30,
  }) {
    _sleepTimer?.cancel();
    _sleepTimerFadeTimer?.cancel();
    _sleepTimerFadePeriodicTimer?.cancel();
    _sleepTimerFadePeriodicTimer = null;
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepTimerEndCurrentSong = endCurrentSong;
    _sleepTimerFadeOut = fadeOut;
    _sleepTimerFadeDurationSeconds = fadeDurationSeconds;

    if (duration > Duration.zero) {
      _sleepTimerEnd = DateTime.now().add(duration);

      if (fadeOut) {
        final fadeStart = duration - Duration(seconds: fadeDurationSeconds);
        if (fadeStart > Duration.zero) {
          _sleepTimerFadeTimer =
              Timer(fadeStart, () => _startFadeOut(fadeDurationSeconds));
        } else {
          _startFadeOut(fadeDurationSeconds);
        }
      }

      _sleepTimer = Timer(duration, () {
        if (endCurrentSong) {
          _sleepTimerEndCurrentSong = true;
          _sleepTimer = null;
          _sleepTimerEnd = null;
          notifyListeners();
        } else {
          _doSleepTimerStop();
        }
      });
    }
    notifyListeners();
  }

  void _startFadeOut([int fadeDurationSeconds = 30]) {
    _sleepTimerFadePeriodicTimer?.cancel();
    final steps = fadeDurationSeconds.clamp(5, 300);
    const stepDuration = Duration(seconds: 1);
    final originalVolume = _audioPlayer.volume > 0
        ? _audioPlayer.volume
        : getEffectiveVolumeForSong(_currentSong);
    int step = 0;
    _sleepTimerFadePeriodicTimer = Timer.periodic(stepDuration, (t) {
      step++;
      final newVolume = originalVolume * (1.0 - step / steps);
      _audioPlayer.setVolume(newVolume.clamp(0.0, 1.0));
      if (step >= steps) {
        t.cancel();
        _sleepTimerFadePeriodicTimer = null;
      }
    });
  }

  void _doSleepTimerStop() {
    _sleepTimerFadePeriodicTimer?.cancel();
    _sleepTimerFadePeriodicTimer = null;
    _audioPlayer.setVolume(getEffectiveVolumeForSong(_currentSong));
    pause();
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepTimerFadeOut = false;
    _sleepTimerFadeDurationSeconds = 30;
    _sleepTimerEndCurrentSong = false;
    notifyListeners();
  }

  void _initializePlayer() {
    _configureAudioSession();
    _replayGainService.initialize();

    _storageService.getVolume().then((savedVolume) {
      _volume = savedVolume;
      _audioPlayer.setVolume(getEffectiveVolumeForSong(_currentSong));
      notifyListeners();
    });

    _storageService.getShuffleMode().then((saved) {
      _shuffleEnabled = saved;
      notifyListeners();
    });

    _storageService.getSmartShuffleTaste().then((saved) {
      _smartShuffleTaste = saved;
      notifyListeners();
    });

    _storageService.getExclusiveLiked().then((saved) {
      _exclusiveLiked = saved;
      notifyListeners();
    });

    _offlineIndexed = _offlineService.initialize().then((_) {
      _offlineService.resumeIncompleteDownloads(_subsonicService);
    }).catchError((Object e) {
      debugPrint('[Player] Offline index failed: $e');
    });

    _storageService.getRepeatMode().then((saved) {
      _repeatMode =
          RepeatMode.values[saved.clamp(0, RepeatMode.values.length - 1)];
      _applyRepeatModeToAudioPlayer();
      notifyListeners();
    });

    _storageService.getGaplessPlayback().then((saved) {
      _gaplessEnabled = saved;
      notifyListeners();
    });

    _playerStateSub = _audioPlayer.playerStateStream.listen(
      (state) {
        _log('player: ${state.playing ? 'playing' : 'not playing'}, '
            '${state.processingState.name}');
        if (_isRenderingRemotely) return;

        final wasPlaying = _isPlaying;
        _isPlaying = state.playing;
        _buffering = state.processingState == ProcessingState.buffering ||
            state.processingState == ProcessingState.loading;

        if (wasPlaying != _isPlaying && !_reactivatingSession) {
          debugPrint(
              '[Player] ${_isPlaying ? 'â–¶ Playing' : 'â¸ Paused'} â€” "${_currentSong?.title ?? 'unknown'}" (${state.processingState.name})');

          if (_isPlaying &&
              (Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
              !_isRenderingRemotely) {
            _windowsPositionTimer?.cancel();
            _lastPolledPosition = null;
            _windowsPositionTimer = Timer.periodic(
              const Duration(milliseconds: 500),
              (_) {
                final pos = _audioPlayer.position;
                if (_lastPolledPosition == null ||
                    pos.inMilliseconds != _lastPolledPosition!.inMilliseconds) {
                  _lastPolledPosition = pos;
                  _position = pos;
                  _positionController.add(pos);
                  _checkAndPreloadNextSong(pos);
                  notifyListeners();
                  _updateAllServices();
                }
              },
            );
          } else {
            _windowsPositionTimer?.cancel();
            _windowsPositionTimer = null;
            _lastPolledPosition = null;
          }
        }

        if (state.processingState == ProcessingState.completed) {
          debugPrint(
              '[Player] âœ“ Song completed: "${_currentSong?.title ?? 'unknown'}"');
          _onSongComplete().catchError(
              (e) => debugPrint('[Player] _onSongComplete error: $e'));
        }

        if (state.processingState == ProcessingState.buffering && !wasPlaying) {
          debugPrint(
              '[Player] âŸ³ Buffering: "${_currentSong?.title ?? 'unknown'}"');
        }

        if (state.processingState == ProcessingState.ready ||
            (state.playing && !wasPlaying)) {
          if (!_isFading) {
            _applyReplayGain(_currentSong).catchError((_) {});
          }
        }

        if (wasPlaying != _isPlaying && !_reactivatingSession) {
          notifyListeners();
          _updateAndroidAuto();
        }
      },
      onError: (error) {
        debugPrint('[Player] State stream error (usually harmless): $error');
      },
    );

    Duration? lastSystemUpdate;
    _positionSub = _audioPlayer.positionStream.listen(
      (position) {
        if (_isRenderingRemotely) return;
        // An idle player has nothing loaded and reports 0, which would overwrite a position restored at
        // launch or adopted from another device before play loads the track at it.
        if (_audioPlayer.processingState == ProcessingState.idle) return;

        takePosition(position);
        _positionController.add(position);
        _checkAndPreloadNextSong(position);
        _checkCrossfade(position);

        if (lastSystemUpdate == null ||
            (position.inMilliseconds - lastSystemUpdate!.inMilliseconds).abs() >
                1000) {
          lastSystemUpdate = position;
          _updateAllServices();
        }
      },
      onError: (error) {
        debugPrint('Position stream error (can be ignored): $error');
      },
    );

    _durationSub = _audioPlayer.durationStream.listen(
      (duration) {
        if (_isRenderingRemotely) return;

        _duration = duration ?? Duration.zero;
        notifyListeners();
        _updateAndroidAuto();
      },
      onError: (error) {
        debugPrint('Duration stream error (can be ignored): $error');
      },
    );

    _currentIndexSub = _audioPlayer.currentIndexStream.listen(
      (index) {
        if (index != null &&
            index != _currentIndex &&
            !_isRenderingRemotely &&
            _concatenatingSource != null) {
          _log('queue position $index'
              '${index >= 0 && index < _queue.length ? ' (${_queue[index].id})' : ''}');
          if (index >= 0 && index < _queue.length) {
            _applyReplayGain(_queue[index]).catchError((_) {});
          }
          _onCurrentIndexChanged(index).catchError((e) {
            debugPrint('[Player] _onCurrentIndexChanged error: $e');
          });
        }
      },
      onError: (error) {
        debugPrint('Current index stream error (can be ignored): $error');
      },
    );
  }

  bool _wasPlayingBeforeInterruption = false;
  bool _isManuallyPaused = false;

  /// Set by stop() and cleared when play() starts, so a stop that lands while
  /// play() is loading the track wins. Separate from [_isManuallyPaused]:
  /// playSong() starts playback without play(), so that flag would stay set
  /// and block resuming after the next call or navigation prompt.
  bool _stopRequested = false;

  Future<void> _fadeOutAndPause() async {
    try {
      if (!_isPlaying) return;
      final currentVol =
          _audioPlayer.volume > 0 ? _audioPlayer.volume : _volume;

      await _audioPlayer.setVolume((currentVol * 0.4).clamp(0.0, 1.0));
      await Future.delayed(const Duration(milliseconds: 100));
      await _audioPlayer.setVolume(0.0);
      await _audioPlayer.pause();
      _isPlaying = false;
      notifyListeners();
      _updateAndroidAuto();

      await _applyReplayGain(_currentSong);
    } catch (_) {
      await _audioPlayer.pause();
      _isPlaying = false;
      notifyListeners();
      await _applyReplayGain(_currentSong);
    }
    _markQueueChanged();
    unawaited(_queueSync.flush());
  }

  Future<void> _fadeInAndResume() async {
    if (_currentSong == null) return;
    try {
      if (!kIsWeb) {
        final session = await AudioSession.instance;
        await session.setActive(true);
      }
      await _applyReplayGain(_currentSong);
      await _audioPlayer.play();
      _isPlaying = true;
      notifyListeners();
      _updateAndroidAuto();
    } catch (e) {
      debugPrint('[Player] Resume error: $e');
      try {
        await _applyReplayGain(_currentSong);
        await _audioPlayer.play();
        _isPlaying = true;
        notifyListeners();
      } catch (_) {}
    }
  }

  Future<void> _configureAudioSession() async {
    if (kIsWeb) return;
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      debugPrint('[Player] AudioSession configured for music playback');

      session.interruptionEventStream.listen((event) async {
        _log('interruption ${event.begin ? 'began' : 'ended'} '
            '(${event.type.name})');
        if (event.begin) {
          if (_isPlaying) {
            _wasPlayingBeforeInterruption = true;
            await _fadeOutAndPause();
          }
        } else {
          if (_wasPlayingBeforeInterruption && !_isManuallyPaused) {
            _wasPlayingBeforeInterruption = false;
            await _fadeInAndResume();
          }
        }
      });

      session.devicesChangedEventStream.listen((event) {
        String outputs(Set<AudioDevice> devices) => [
              for (final d in devices)
                if (d.isOutput) '${d.name} (${d.type.name})'
            ].join(', ');
        final added = outputs(event.devicesAdded);
        final removed = outputs(event.devicesRemoved);
        if (added.isNotEmpty) _log('output added: $added');
        if (removed.isNotEmpty) _log('output removed: $removed');
      });

      session.becomingNoisyEventStream.listen((_) async {
        _log('output lost (headphones gone)');
        if (_isPlaying) {
          _wasPlayingBeforeInterruption = false;
          _isManuallyPaused = true;
          await _fadeOutAndPause();
        }
      });
    } catch (e) {
      debugPrint('[Player] AudioSession configuration failed: $e');
    }
  }

  final bool _audioFocusDenied = false;
  bool get audioFocusDenied => _audioFocusDenied;

  VoidCallback? onAudioFocusDenied;

  Future<void> _ensureAudioFocus(Future<void> Function() onGranted) async {
    if (!kIsWeb) {
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);
      } catch (e) {
        debugPrint('[Player] setActive error: $e');
      }
    }
    await onGranted();
  }

  Future<void> _onSongComplete() async {
    retireCurrentTrack();

    _check50SongsMilestone()
        .catchError((e) => debugPrint('[Player] Milestone check error: $e'));

    if (_sleepTimerEndCurrentSong) {
      _doSleepTimerStop();
      return;
    }

    if (_concatenatingSource != null && !_isRenderingRemotely) {
      if (_repeatMode == RepeatMode.one) {
        await seek(Duration.zero);
        await play();
        return;
      } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
        await _seekToIndex(Duration.zero, 0);
        await play();
        return;
      }
      await _handleEndOfQueue();
      return;
    }

    if (_repeatMode == RepeatMode.one ||
        (_repeatMode == RepeatMode.all && _queue.length == 1)) {
      await seek(Duration.zero);
      await play();
    } else if (_currentIndex < _queue.length - 1 ||
        _repeatMode == RepeatMode.all ||
        _shuffleEnabled) {
      _checkAndRefillAutoQueue().catchError((_) {});
      await skipNext();
    } else if (_isRadioQueue || _autoDjService.isEnabled) {
      await _checkAndRefillAutoQueue();
      if (_currentIndex < _queue.length - 1) {
        await skipNext();
      } else {
        await _handleEndOfQueue();
      }
    } else {
      await _handleEndOfQueue();
    }
  }

  Future<void> _handleEndOfQueue() async {
    if (_autoDjService.isEnabled || _isRadioQueue) {
      await _checkAndRefillAutoQueue();

      if (_currentIndex < _queue.length - 1) {
        await skipToIndex(_currentIndex + 1);
      }
    }
  }

  Future<void> _checkAndRefillAutoQueue() async {
    if (_isRefillingQueue) return;
    final bool shouldRefillAutoDj = _autoDjService.isEnabled &&
        _autoDjService.shouldAddSongs(_currentIndex, _queue.length);
    final bool shouldRefillRadio =
        _isRadioQueue && (_queue.length - _currentIndex <= 3);

    if (!shouldRefillAutoDj && !shouldRefillRadio) return;

    _isRefillingQueue = true;
    try {
      if (shouldRefillAutoDj) {
        await _addAutoDjSongs();
      } else if (shouldRefillRadio && _refill == QueueRefill.smartShuffle) {
        await _fetchHeardElsewhere();
        await _appendToQueue(
            _smartShufflePicks(_smartShuffleBatch, reasons: _pickReasons));
      } else if (shouldRefillRadio) {
        final seedSong = _queue.isNotEmpty ? _queue.last : _currentSong;
        if (seedSong != null) {
          await _fetchAndQueueRadioTracks(seedSong, isRefill: true);
        }
      }
    } catch (e) {
      debugPrint('[Player] _checkAndRefillAutoQueue error: $e');
    } finally {
      _isRefillingQueue = false;
    }
  }

  Future<void> _check50SongsMilestone() async {
    final count = await _storageService.incrementListenedSongsCount();
    final alreadyShown = await _storageService.is50SongsMilestoneShown();

    if (count >= 50 && !alreadyShown) {
      final isForeground =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      if (isForeground) {
        await _storageService.set50SongsMilestoneShown(true);
        await _storageService.set50SongsMilestonePending(false);
        await pause();
        onMilestone50Triggered?.call();
      } else {
        await _storageService.set50SongsMilestonePending(true);
      }
    }
  }

  Future<void> checkPending50Milestone() async {
    final isPending = await _storageService.is50SongsMilestonePending();
    final isShown = await _storageService.is50SongsMilestoneShown();
    final isForeground =
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

    if (isPending && !isShown && isForeground) {
      await _storageService.set50SongsMilestoneShown(true);
      await _storageService.set50SongsMilestonePending(false);
      await pause();
      onMilestone50Triggered?.call();
    }
  }

  Future<void> playSongWithRadio(Song song) async {
    _refill = QueueRefill.radio;
    _pickReasons = {};
    _setQueueSource(null);
    await playSong(song, keepRefill: true);

    _fetchAndQueueRadioTracks(song).catchError((e) {
      debugPrint('[Player] _fetchAndQueueRadioTracks error: $e');
    });
  }

  Future<void> _fetchAndQueueRadioTracks(Song song,
      {bool isRefill = false}) async {
    if (!isRefill && _currentSong?.id != song.id) return;
    try {
      var source = RadioSource.similar;
      List<Song> similar =
          await _subsonicService.getSimilarSongs(song.id, count: 25);

      if (similar.isEmpty &&
          song.genre != null &&
          song.genre!.trim().isNotEmpty) {
        try {
          similar = await _subsonicService.getRandomSongs(
              size: 25, genre: song.genre!.trim());
          source = RadioSource.genre;
        } catch (_) {}
      }

      if (similar.isEmpty &&
          song.artistId != null &&
          song.artistId!.trim().isNotEmpty) {
        try {
          similar = await _subsonicService.getArtistTopSongs(song.artistId!,
              count: 25);
          source = RadioSource.artistTopSongs;
        } catch (_) {}
      }
      if (similar.isEmpty &&
          song.artist != null &&
          song.artist!.trim().isNotEmpty) {
        try {
          final res = await _subsonicService.search(song.artist!);
          similar = res.songs.where((s) => s.id != song.id).toList();
          source = RadioSource.artistSearch;
        } catch (_) {}
      }

      if (similar.isEmpty) {
        try {
          similar = await _subsonicService.getRandomSongs(size: 25);
          source = RadioSource.random;
        } catch (_) {}
      }

      if (similar.isNotEmpty) {
        final existingIds = _queue.map((s) => s.id).toSet();
        final toAdd = similar
            .where((s) => !existingIds.contains(s.id) && !_heldForItsPlaylist(s))
            .toList();
        if (toAdd.isNotEmpty) {
          _queue.addAll(toAdd);
          for (final s in toAdd) {
            _pickReasons[s.id] =
                RadioPick(seedTitle: song.title, source: source);
          }
          if (_concatenatingSource != null && !_isRenderingRemotely) {
            for (final s in toAdd) {
              try {
                final source = await _buildAudioSourceForSong(s);
                _concatenatingSource!.add(source);
              } catch (e) {
                debugPrint(
                    'Error adding radio song to concatenating source: $e');
              }
            }
          }
          if (_upnpService.isConnected && _currentIndex + 1 < _queue.length) {
            _queueNextSongForUpnp(_queue[_currentIndex + 1]).catchError((_) {});
          }
          notifyListeners();
          _saveQueueState();
          debugPrint(
              '[Player] Auto queue refilled with ${toAdd.length} similar songs based on "${song.title}"');
        }
      }
    } catch (e) {
      debugPrint('[Player] _fetchAndQueueRadioTracks failed: $e');
    }
  }

  @override

  /// Plays [song], from [playlist] when given. [keepRefill] keeps a radio or Smart Shuffle going: for moves
  /// within the current queue (a skip, a removal, a switch of output) and for the actions that start one.
  /// Any other call starts a new queue and ends it, with [reasons] saying why its songs were picked, and
  /// [fromPlaylist] the server playlist it plays, if any (isolatedPlaylist).
  Future<void> playSong(
    Song song, {
    List<Song>? playlist,
    int? startIndex,
    Duration? initialPosition,
    bool keepRefill = false,
    Map<String, PickReason>? reasons,
    String? fromPlaylist,
  }) async {
    if (!keepRefill) {
      _refill = QueueRefill.none;
      _pickReasons = {...?reasons};
      _setQueueSource(fromPlaylist);
    }
    if (_currentSong?.id == song.id && !_isPlayingRadio) {
      if (initialPosition != null && initialPosition > Duration.zero) {
        await seek(initialPosition);
      }
      if (!_isPlaying) {
        await play(adoptRemote: false);
      }
      return;
    }

    _isPlayingRadio = false;
    _currentRadioStation = null;

    if (_jukeboxService.enabled) {
      final targetPlaylist = (playlist ?? [song]).toList();
      final targetIndex = startIndex ??
          targetPlaylist
              .indexWhere((s) => s.id == song.id)
              .clamp(0, targetPlaylist.length - 1);
      await _jukeboxService.setQueue(
        _subsonicService,
        targetPlaylist,
        startIndex: targetIndex,
      );
      _isPlaying = true;
      _isLoading = false;
      notifyListeners();
      _updateAllServices();
      _updateAndroidAuto();
      return;
    }

    debugPrint(
        '[Player] â–¶ playSong: "${song.title}" by ${song.artist ?? 'unknown'} (id=${song.id} local=${song.isLocal})');
    _isLoading = true;
    notifyListeners();

    try {
      if (playlist != null) {
        bool isSameQueue = _queue.length == playlist.length;
        if (isSameQueue) {
          for (int i = 0; i < _queue.length; i++) {
            if (_queue[i].id != playlist[i].id) {
              isSameQueue = false;
              break;
            }
          }
        }

        if (isSameQueue &&
            _concatenatingSource != null &&
            !_isRenderingRemotely) {
          final targetIndex =
              startIndex ?? playlist.indexWhere((s) => s.id == song.id);
          if (targetIndex != -1 && targetIndex != _currentIndex) {
            _isCrossfadingOut = false;
            if (targetIndex >= 0 && targetIndex < _queue.length) {
              _applyReplayGain(_queue[targetIndex]).catchError((_) {});
            }
            await _seekToIndex(Duration.zero, targetIndex);
            return;
          } else if (targetIndex == _currentIndex && !_isPlaying) {
            await play();
            return;
          }
        }

        _queue = List.from(playlist);
        _currentIndex =
            startIndex ?? playlist.indexWhere((s) => s.id == song.id);
        if (_currentIndex == -1) _currentIndex = 0;
        _shuffleHistory.clear();
      } else if (_queue.isEmpty || !_queue.any((s) => s.id == song.id)) {
        _queue = [song];
        _currentIndex = 0;
        _shuffleHistory.clear();
      } else {
        _currentIndex = startIndex ?? _queue.indexWhere((s) => s.id == song.id);
      }
      _currentSong = song;
      _lastPreloadedSongId = null;
      _resolvedArtworkUrl = _resolveInitialArtworkUrl(song);
      _position = Duration.zero;

      _resetScrobbleTracking(song);
      notifyListeners();
      _saveQueueState();

      _updateAndroidAuto();

      _refreshArtworkUrl().catchError((_) {});

      Timer(const Duration(milliseconds: 1200), () {
        final next = _getNextSongToPreload();
        if (next != null && next.id != song.id) {
          _preloadSong(next).catchError((_) {});
        }
      });

      if (_castService.isConnected) {
        _castWasPlaying = false;
        if (_audioPlayer.playing) await _audioPlayer.stop();

        final playUrl = song.isLocal == true && song.path != null
            ? Uri.file(song.path!).toString()
            : await _subsonicService.resolveStreamUrlAsync(song);
        final coverUrl = song.isLocal == true && song.coverArt != null
            ? song.coverArt!
            : _subsonicService.getCoverArtUrl(song.coverArt ?? song.id,
                size: 800);
        final mimeType =
            song.contentType ?? UpnpService.mimeTypeFromSuffix(song.suffix);

        final success = await _castService.loadMedia(
          url: playUrl,
          title: song.title,
          artist: song.artist ?? 'Unknown Artist',
          imageUrl: coverUrl,
          albumName: song.album,
          trackNumber: song.track,
          duration:
              song.duration != null ? Duration(seconds: song.duration!) : null,
          playPosition: initialPosition ?? Duration.zero,
          contentType: mimeType,
          autoPlay: true,
        );

        if (song.isLocal != true) {
          if (_offlineService.isOfflineMode) {
            _offlineService.queueScrobble(song.id, submission: false);
          } else {
            _subsonicService
                .scrobble(song.id, submission: false)
                .catchError((e) {
              _offlineService.queueScrobble(song.id, submission: false);
            });
          }
        }

        _isPlaying = success;
        _isLoading = false;
        if (initialPosition != null && initialPosition > Duration.zero) {
          _position = initialPosition;
          _positionController.add(initialPosition);
        }
        notifyListeners();
        _updateAllServices();
        _updateAndroidAuto();
        return;
      } else if (_upnpService.isConnected) {
        // Claim this switch. Each await below lets another press start a
        // second pipeline; without a token an older one's Stop can land after
        // a newer one's Play, leaving the renderer on a track nobody asked for.
        final switchGeneration = ++_remoteSwitchGeneration;
        bool superseded() {
          if (switchGeneration == _remoteSwitchGeneration) return false;
          debugPrint('UPnP: switch #$switchGeneration superseded by '
              '#$_remoteSwitchGeneration â€” abandoning "${song.title}"');
          return true;
        }

        _upnpWasPlaying = false;
        debugPrint(
          'UPnP: playSong() taking UPnP branch, isConnected=${_upnpService.isConnected}',
        );
        if (_audioPlayer.playing) await _audioPlayer.stop();
        if (superseded()) return;

        final playUrl = song.isLocal == true && song.path != null
            ? Uri.file(song.path!).toString()
            : await _subsonicService.resolveStreamUrlAsync(song);
        if (superseded()) return;

        try {
          final mimeType =
              song.contentType ?? UpnpService.mimeTypeFromSuffix(song.suffix);
          final success = await _upnpService.loadAndPlay(
            url: playUrl,
            title: song.title,
            artist: song.artist ?? 'Unknown Artist',
            album: song.album,
            albumArtUrl: song.coverArt != null
                ? _subsonicService.getCoverArtUrl(song.coverArt, size: 800)
                : null,
            durationSecs: song.duration,
            contentType: mimeType,
          );
          if (superseded()) return;
          if (!success) {
            _upnpService.disconnect();
            debugPrint(
                'UPnP playback failed (retries exhausted), disconnected');
            return;
          }
        } catch (e) {
          // A superseded switch must not tear down the connection a newer one
          // is using.
          if (superseded()) return;
          _upnpService.disconnect();
          debugPrint('UPnP playback failed, disconnected: $e');
          rethrow;
        }
        _currentUpnpTrackUrl = UpnpService.canonicalUri(playUrl);
        // Anything pre-queued belonged to the track we just replaced.
        _nextUpnpTrackUrl = null;
        _isPlaying = true;
        _isLoading = false;
        if (initialPosition != null && initialPosition > Duration.zero) {
          _position = initialPosition;
          _positionController.add(initialPosition);
          await _upnpService.seek(initialPosition);
        }
        notifyListeners();
        _updateAllServices();
        _updateAndroidAuto();

        if (_currentIndex + 1 < _queue.length) {
          _queueNextSongForUpnp(_queue[_currentIndex + 1]).catchError((_) {});
        }
        return;
      } else {
        _isCrossfadingOut = false;
        _localSourceStale = false;

        final youtubeSource = song.isLocal != true
            ? await _subsonicService.getYoutubeAudioSource(song)
            : null;

        if (youtubeSource != null) {
          _concatenatingSource = null;
          await _audioPlayer.setAudioSource(youtubeSource);
          await _applyReplayGain(song);
          await _ensureAudioFocus(() => _audioPlayer.play());
        } else if (_subsonicService.isYoutube) {
          _concatenatingSource = null;
          final String playUrl;
          if (song.isLocal == true && song.path != null) {
            playUrl = Uri.file(song.path!).toString();
          } else {
            final offlinePath = _offlineService.getLocalPath(song.id);
            if (offlinePath != null) {
              playUrl = 'file://$offlinePath';
            } else {
              playUrl = await _subsonicService.resolveStreamUrlAsync(song);
            }
          }
          await _audioPlayer.setUrl(playUrl);
          await _applyReplayGain(song);
          await _ensureAudioFocus(() => _audioPlayer.play());
        } else if (_gaplessEnabled) {
          try {
            await _buildAndSetConcatenatingSource(initialIndex: _currentIndex);
          } catch (e) {
            if (!_hasPlayedOnce) {
              debugPrint(
                'First playback failed (Android 16 Media3 issue), retrying: $e',
              );
              await Future.delayed(const Duration(milliseconds: 100));
              await _buildAndSetConcatenatingSource(
                  initialIndex: _currentIndex);
              _hasPlayedOnce = true;
            } else {
              rethrow;
            }
          }
          await _applyReplayGain(song);
          await _ensureAudioFocus(() => _audioPlayer.play());
        } else {
          final String playUrl;
          if (song.isLocal == true && song.path != null) {
            playUrl = Uri.file(song.path!).toString();
          } else {
            final offlinePath = _offlineService.getLocalPath(song.id);
            if (offlinePath != null) {
              playUrl = 'file://$offlinePath';
            } else {
              final maxBitRate = _transcodingService.enabled
                  ? _transcodingService.currentBitRate
                  : null;
              final format = _transcodingService.enabled
                  ? _transcodingService.format
                  : null;
              playUrl = _subsonicService.getStreamUrl(song.id,
                  maxBitRate: maxBitRate, format: format);
            }
          }

          if (song.isLocal == true ||
              _offlineService.getLocalPath(song.id) != null) {
            await _audioPlayer.setUrl(playUrl);
          } else if (_transcodingService.enabled && !_gaplessEnabled) {
            final cacheDir = await getTemporaryDirectory();
            final cacheFile = File(
              '${cacheDir.path}/musly_stream_${song.id.hashCode}.tmp',
            );

            await _audioPlayer.setAudioSource(
              LockCachingAudioSource(
                Uri.parse(playUrl),
                cacheFile: cacheFile,
                tag: song.id,
              ),
            );
          } else {
            await _audioPlayer.setAudioSource(
              AudioSource.uri(
                Uri.parse(playUrl),
                tag: song.id,
              ),
            );
          }
          await _applyReplayGain(song);
          await _ensureAudioFocus(() => _audioPlayer.play());
        }

        if (initialPosition != null && initialPosition > Duration.zero) {
          await _audioPlayer.seek(initialPosition);
        }
      }

      if (song.isLocal != true) {
        if (_offlineService.isOfflineMode) {
          _offlineService.queueScrobble(song.id, submission: false);
        } else {
          _subsonicService.scrobble(song.id, submission: false).catchError((e) {
            _offlineService.queueScrobble(song.id, submission: false);
          });

          _offlineService
              .flushPendingScrobbles(_subsonicService)
              .catchError((e) {
            debugPrint('Scrobble flush failed: $e');
          });
          _subsonicService.flushPendingStars().catchError((e) {
            debugPrint('Star flush failed: $e');
          });
        }
      }

      _updateAndroidAuto();
    } catch (e) {
      debugPrint('[Player] âœ— Error playing song "${song.title}": $e');
      _isPlaying = false;
      _position = Duration.zero;
      _updateAndroidAuto();
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> playRadioStation(RadioStation station) async {
    if (_isPlayingRadio && _currentRadioStation?.id == station.id) {
      await togglePlayPause();
      return;
    }

    _isLoading = true;
    notifyListeners();

    try {
      _currentSong = null;
      _queue = [];
      _currentIndex = -1;
      _isPlayingRadio = true;
      _currentRadioStation = station;
      _position = Duration.zero;
      _duration = Duration.zero;

      try {
        await _audioPlayer.setUrl(station.streamUrl);
      } catch (e) {
        if (!_hasPlayedOnce) {
          debugPrint(
            'First radio playback failed (Android 16 Media3 issue), retrying: $e',
          );
          await Future.delayed(const Duration(milliseconds: 100));
          await _audioPlayer.setUrl(station.streamUrl);
          _hasPlayedOnce = true;
        } else {
          rethrow;
        }
      }

      await _audioPlayer.setVolume(_volume);

      await _ensureAudioFocus(() => _audioPlayer.play());

      _updateSystemServicesForRadio(station);
    } catch (e) {
      debugPrint('Error playing radio station: $e');
      _isPlaying = false;
      _isPlayingRadio = false;
      _currentRadioStation = null;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void stopRadio() {
    if (_isPlayingRadio) {
      _audioPlayer.stop();
      _isPlayingRadio = false;
      _currentRadioStation = null;
      _isPlaying = false;

      notifyListeners();
    }
  }

  void _updateSystemServicesForRadio(RadioStation station) {
    _windowsService.updatePlaybackState(
      song: null,
      isPlaying: true,
      position: Duration.zero,
      duration: Duration.zero,
      artworkUrl: null,
    );
  }

  @override

  /// [adoptRemote] false resumes this device's own queue whatever another device saved: for a song the
  /// user just picked.
  Future<void> play({bool adoptRemote = true}) async {
    _log('play requested at ${_position.inSeconds} s'
        '${_currentSong == null ? ', no song' : ''}');
    final adopt = adoptRemote && !_isPlaying;
    _isManuallyPaused = false;
    _stopRequested = false;
    if (adopt) {
      // Claimed before the server is asked: a second press toggles to pause, and a pause or stop that
      // arrives meanwhile wins over this play (checked below, before playback starts).
      _isPlaying = true;
      notifyListeners();
      final asked = Stopwatch()..start();
      final adopted = await adoptRemoteQueue(forPlay: true);
      _log("other device's queue ${adopted ? 'taken over' : 'not taken'} "
          '(${asked.elapsedMilliseconds} ms)');
    }
    // A song restored at launch is timed from when it first plays, so the listen is counted (and the time
    // the app sat idle before is not), as heard up to where it was restored.
    if (_currentSong case final song? when _trackedSong?.id != song.id) {
      _resetScrobbleTracking(song, heard: _position);
    }
    _wasPlayingBeforeInterruption = false;

    if (_jukeboxService.enabled) {
      _isPlaying = true;
      notifyListeners();
      _updateAndroidAuto();
      await _jukeboxService.play(_subsonicService);
      return;
    }
    if (_castService.isConnected) {
      _isPlaying = true;
      notifyListeners();
      _updateAndroidAuto();
      if (_currentSong != null && _castService.mediaState.title == null) {
        await playSong(_currentSong!,
            initialPosition: _position, keepRefill: true);
      } else {
        await _castService.play();
      }
      return;
    } else if (_upnpService.isConnected) {
      _isPlaying = true;
      notifyListeners();
      _updateAndroidAuto();
      if (_upnpService.pollingSuspended) {
        await _resumeIdleRenderer();
      } else {
        await _upnpService.play();
      }
      return;
    } else {
      _isPlaying = true;
      notifyListeners();
      _updateAndroidAuto();

      if (_currentSong != null &&
          (_localSourceStale ||
              _audioPlayer.audioSource == null ||
              _audioPlayer.processingState == ProcessingState.idle ||
              _audioPlayer.processingState == ProcessingState.completed)) {
        await _prepareCurrentSong();
      }
      // Nothing to play (empty queue) or the track failed to load. Calling
      // play() anyway leaves just_audio "playing" an empty player: the media
      // session then shows a pause button that does nothing, and a car or
      // watch play/pause press, which audio_service turns into a toggle, has
      // nothing to pause. A radio station has no current song: just_audio
      // reloads its stream itself when play() is called after a stop.
      if (!_isPlayingRadio &&
          _audioPlayer.processingState == ProcessingState.idle) {
        _log('play gave up: nothing loaded');
        _isPlaying = false;
        notifyListeners();
        _updateAndroidAuto();
        return;
      }
      // A pause or stop that arrived while the track was loading wins: it had
      // nothing to act on yet. Media commands held at startup arrive together.
      // Checked before taking audio focus, which would pause another app, and
      // again before each play below.
      if (_isManuallyPaused || _stopRequested) {
        _log('play dropped: a pause or stop came first');
        return;
      }
      await _ensureAudioFocus(() async {
        try {
          await _applyReplayGain(_currentSong);
          if (_isManuallyPaused || _stopRequested) return;
          await _audioPlayer.play();
          await _fadeIn();
        } catch (e) {
          debugPrint('Error playing audio: $e, attempting recovery...');
          if (_currentSong != null) {
            await _prepareCurrentSong();
            await _applyReplayGain(_currentSong);
            if (_isManuallyPaused || _stopRequested) return;
            await _audioPlayer.play();
            await _fadeIn();
          }
        }
      });
      _isPlaying = _audioPlayer.playing;
      _log('play ${_isPlaying ? 'started' : 'did not start'}');
      unawaited(_logOutputs());
      notifyListeners();
      _updateAndroidAuto();
    }
  }

  void _log(String event) => unawaited(PlaybackLog.instance.record(event));

  /// Where the sound goes, for a play that came out of the phone's speaker instead of the headphones.
  Future<void> _logOutputs() async {
    if (kIsWeb || !(Platform.isIOS || Platform.isAndroid)) return;
    try {
      final devices =
          await (await AudioSession.instance).getDevices(includeInputs: false);
      _log('output: ${[
        for (final d in devices) '${d.name} (${d.type.name})'
      ].join(', ')}');
    } catch (e) {
      _log('output unknown: $e');
    }
  }

  /// Shows the current song, paused, in the system's media session (the lock screen, what a headphone press
  /// would start), as playing it would. False when there is nothing this app would play itself: no song,
  /// playing or loading already, or another device renders.
  bool showPausedInMediaSession() {
    if (_currentSong == null ||
        _isPlaying ||
        _isLoading ||
        _isRenderingRemotely ||
        _jukeboxService.enabled) {
      return false;
    }
    _updateAndroidAuto();
    _audioHandler.republishPlaybackState();
    return true;
  }

  Future<void> pause() async {
    _log('pause requested');
    final wasPlaying = _isPlaying;
    _isManuallyPaused = true;
    _wasPlayingBeforeInterruption = false;

    _isPlaying = false;
    notifyListeners();
    _updateAndroidAuto();

    if (_jukeboxService.enabled) {
      await _jukeboxService.pause(_subsonicService);
    }
    if (_castService.isConnected) {
      await _castService.pause();
    }
    if (_upnpService.isConnected) {
      await _upnpService.pause();
    }

    try {
      await _fadeOut(onComplete: () async {
        await _audioPlayer.pause();
      });
    } catch (e) {
      await _audioPlayer.pause();
    }

    // Only a pause that stopped something is a change: a media key on a device that merely restored its
    // queue must not push that queue over another device's.
    if (wasPlaying) {
      _markQueueChanged();
      unawaited(_queueSync.flush());
    }
  }

  Future<void> pauseLocal() async {
    try {
      await _audioPlayer.pause();
    } catch (_) {}
    _isPlaying = false;
    notifyListeners();
  }

  Future<void> stop() async {
    _log('stop requested');
    // Like a pause, a stop wins over a local play() still loading the track.
    _stopRequested = true;
    if (_isPlaying) {
      // Pushed before the position is reset: where it stopped is where another device should resume.
      _markQueueChanged();
      unawaited(_queueSync.flush());
    }
    if (_castService.isConnected) {
      await _castService.stop();
    } else if (_upnpService.isConnected) {
      _upnpWasPlaying = false;
      await _upnpService.stop();
    } else {
      await _audioPlayer.stop();
    }

    _isPlaying = false;
    _position = Duration.zero;
    notifyListeners();
    _updateAndroidAuto();
  }

  void _stopFade() {
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _isFading = false;
  }

  Future<void> _fadeIn() async {
    _stopFade();

    final targetVolume = getEffectiveVolumeForSong(_currentSong);

    if (!_fadeSettingsService.getFadeEnabled()) {
      await _audioPlayer.setVolume(targetVolume);
      return;
    }

    final fadeDurationMs = _fadeSettingsService.getFadeDurationMs();
    final steps = 20;
    final stepDurationMs = fadeDurationMs ~/ steps;
    final volumeStep = targetVolume / steps;

    _isFading = true;
    await _audioPlayer.setVolume(0.0);

    var currentStep = 0;
    _fadeTimer =
        Timer.periodic(Duration(milliseconds: stepDurationMs), (timer) async {
      if (!_isFading || currentStep >= steps) {
        timer.cancel();
        _isFading = false;
        return;
      }
      currentStep++;
      final newVolume = volumeStep * currentStep;
      await _audioPlayer.setVolume(newVolume.clamp(0.0, targetVolume));
    });
  }

  Future<void> _fadeOut({Future<void> Function()? onComplete}) async {
    _stopFade();

    if (!_fadeSettingsService.getFadeEnabled()) {
      if (onComplete != null) await onComplete();
      return;
    }

    final fadeDurationMs = _fadeSettingsService.getFadeDurationMs();
    final steps = 10;
    final stepDurationMs = fadeDurationMs ~/ steps;
    final currentVolume = _audioPlayer.volume;
    final volumeStep = currentVolume / steps;

    _isFading = true;
    final completer = Completer<void>();

    var currentStep = 0;
    _fadeTimer =
        Timer.periodic(Duration(milliseconds: stepDurationMs), (timer) async {
      if (!_isFading || currentStep >= steps) {
        timer.cancel();
        _isFading = false;
        if (onComplete != null) await onComplete();
        if (!completer.isCompleted) completer.complete();
        return;
      }
      currentStep++;
      final newVolume = currentVolume - (volumeStep * currentStep);
      await _audioPlayer.setVolume(newVolume.clamp(0.0, 1.0));
    });

    await completer.future.timeout(
      Duration(milliseconds: fadeDurationMs + 200),
      onTimeout: () {
        _stopFade();
        if (onComplete != null) onComplete();
      },
    );
  }

  Future<void> togglePlayPause() async {
    if (_isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seek(Duration position) async {
    _position = position;
    notifyListeners();
    _markQueueChanged();

    if (_jukeboxService.enabled) {
      return;
    }
    if (_castService.isConnected) {
      _position = position;
      _positionController.add(position);
      notifyListeners();
      await _castService.seek(position);
      return;
    } else if (_upnpService.isConnected) {
      _position = position;
      _positionController.add(position);
      notifyListeners();
      await _upnpService.seek(position);
      return;
    } else {
      if (_concatenatingSource != null && _currentIndex >= 0) {
        await _seekToIndex(position, _currentIndex);
      } else {
        await _audioPlayer.seek(position);
      }
    }
  }

  Future<void> seekToProgress(double progress) async {
    final position = Duration(
      milliseconds: (progress * _duration.inMilliseconds).round(),
    );
    await seek(position);
  }

  Future<void> skipNext() async {
    if (_jukeboxService.enabled) {
      await _jukeboxService.skipNext(_subsonicService);
      return;
    }

    if (_autoDjService.shouldAddSongs(_currentIndex, _queue.length) ||
        (_isRadioQueue && _queue.length - _currentIndex <= 3)) {
      _checkAndRefillAutoQueue().catchError((_) {});
    }

    // A queue that refills itself (Smart Shuffle, a song radio) is already in the order it was picked. Jumping
    // within it at random keeps replaying the same songs and rarely reaches the end, where the refill comes.
    final shuffleHere = _shuffleEnabled && _queue.length > 1 && !_isRadioQueue;

    if (_concatenatingSource != null && !_isRenderingRemotely) {
      if (shuffleHere) {
        _shuffleHistory.add(_currentSong!.id);
        if (_shuffleHistory.length > 50) _shuffleHistory.removeAt(0);
        int next;
        do {
          next = Random().nextInt(_queue.length);
        } while (next == _currentIndex);
        await _seekToIndex(Duration.zero, next);
      } else if (_currentIndex < _queue.length - 1) {
        await _seekToIndex(Duration.zero, _currentIndex + 1);
      } else if (_isRadioQueue || _autoDjService.isEnabled) {
        await _checkAndRefillAutoQueue();
        if (_currentIndex < _queue.length - 1) {
          await _seekToIndex(Duration.zero, _currentIndex + 1);
        }
      } else if (_repeatMode == RepeatMode.all) {
        await _seekToIndex(Duration.zero, 0);
      }
      return;
    }

    if (shuffleHere) {
      _shuffleHistory.add(_currentSong!.id);
      if (_shuffleHistory.length > 50) _shuffleHistory.removeAt(0);
      int next;
      do {
        next = Random().nextInt(_queue.length);
      } while (next == _currentIndex);
      await skipToIndex(next);
    } else if (_currentIndex < _queue.length - 1) {
      _checkAndRefillAutoQueue().catchError((_) {});
      await skipToIndex(_currentIndex + 1);
    } else if (_isRadioQueue || _autoDjService.isEnabled) {
      await _checkAndRefillAutoQueue();
      if (_currentIndex < _queue.length - 1) {
        await skipToIndex(_currentIndex + 1);
      }
    } else if (_subsonicService.isYoutube && _currentSong != null) {
      final moreSimilar =
          await _subsonicService.getSimilarSongs(_currentSong!.id, count: 20);
      final existingIds = _queue.map((s) => s.id).toSet();
      final toAdd =
          moreSimilar.where((s) => !existingIds.contains(s.id)).toList();
      if (toAdd.isNotEmpty) {
        _queue.addAll(toAdd);
        notifyListeners();
        _saveQueueState();
        await skipToIndex(_currentIndex + 1);
      }
    } else if (_repeatMode == RepeatMode.all) {
      if (_queue.length == 1) {
        await seek(Duration.zero);
        await play();
      } else {
        await skipToIndex(0);
      }
    }
  }

  Future<void> _addAutoDjSongs() async {
    if (!_autoDjService.isEnabled) return;

    try {
      final songsToAdd = await _autoDjService.getSongsToQueue(
        currentSong: _currentSong,
        currentQueue: _queue,
        availableSongs: _libraryProvider?.cachedAllSongs,
      );

      if (songsToAdd.isNotEmpty) {
        await _appendToQueue(songsToAdd);
        debugPrint('Auto DJ added ${songsToAdd.length} songs to queue');
      }
    } catch (e) {
      debugPrint('Auto DJ error: $e');
    }
  }

  /// Adds [songs] to the end of the queue, and to whatever plays it: the gapless source, or UPnP's next.
  Future<void> _appendToQueue(List<Song> songs) async {
    if (songs.isEmpty) return;
    _queue.addAll(songs);
    if (_concatenatingSource != null && !_isRenderingRemotely) {
      for (final song in songs) {
        try {
          _concatenatingSource!.add(await _buildAudioSourceForSong(song));
        } catch (e) {
          debugPrint('Error adding ${song.id} to the gapless source: $e');
        }
      }
    }
    if (_upnpService.isConnected && _currentIndex + 1 < _queue.length) {
      _queueNextSongForUpnp(_queue[_currentIndex + 1]).catchError((_) {});
    }
    notifyListeners();
    _saveQueueState();
  }

  int _listenSerial = 0;

  /// Rises each time the current song starts over as a new listen: by itself (repeat one, or repeat all on a
  /// one-song queue), or with Back from its last fifth. The playback reporter judges it like a change of song.
  int get listenSerial => _listenSerial;

  /// Takes a position the audio player reported. With repeat one (or repeat all on a one-song queue) the
  /// player starts the song over itself, reporting no completion and no change of track, so a position back at the start right after one late
  /// in the song is taken as that restart: the listen ends, and a new one begins. A seek sets [_position]
  /// to its target before the player reports it, so seeking back is not taken for one; nor is a jump back
  /// with little of the song heard (a load that reports 0 before it reaches a restored position).
  @visibleForTesting
  void takePosition(Duration position) {
    final song = _currentSong;
    final loops = _repeatMode == RepeatMode.one ||
        (_repeatMode == RepeatMode.all && _queue.length == 1);
    if (loops && song != null) {
      final length = _lengthOf(song);
      if (length > Duration.zero &&
          _position >= length * 0.6 &&
          position < const Duration(seconds: 5) &&
          _trackedHeard >= length * 0.5) {
        _listenAgain(song);
      }
    }
    _position = position;
  }

  /// The audio player's duration, or the song's own until the player knows it.
  Duration _lengthOf(Song song) => _duration > Duration.zero
      ? _duration
      : Duration(seconds: song.duration ?? 0);

  /// Ends the listen to [song] and starts another of the same song.
  void _listenAgain(Song song) {
    _resetScrobbleTracking(song, again: true);
    _listenSerial++;
    notifyListeners();
  }

  double _smartShuffleTaste = SmartShuffle.neutralTaste;

  /// Smart Shuffle's slider: 0 plays the songs heard least, 1 those liked most, the middle goes by the draw
  /// alone (SmartShuffle.rank).
  double get smartShuffleTaste => _smartShuffleTaste;

  bool _exclusiveLiked = false;

  /// Smart Shuffle's Exclusive Liked mode, entered by holding the slider past its right end: only favourites
  /// and songs played more than [exclusivePlays] times, with no week's rest between plays, in random order.
  bool get exclusiveLiked => _exclusiveLiked;

  /// Plays above which a song counts as liked in Exclusive Liked mode, starred or not.
  static const exclusivePlays = 20;

  /// Enters Exclusive Liked mode ([on]), the slider left at its right end, or leaves it. A running Smart
  /// Shuffle re-picks the songs after the current one at once.
  Future<void> setExclusiveLiked(bool on) async {
    _exclusiveLiked = on;
    if (on) {
      _smartShuffleTaste = 1;
      unawaited(_storageService.saveSmartShuffleTaste(_smartShuffleTaste));
    }
    unawaited(_storageService.saveExclusiveLiked(on));
    _markQueueChanged();
    notifyListeners();
    if (isSmartShuffle) await smartShuffle();
  }

  /// Moves the slider. A running Smart Shuffle re-picks the songs after the current one at once.
  Future<void> setSmartShuffleTaste(double taste) async {
    _smartShuffleTaste = taste.clamp(0.0, 1.0);
    unawaited(_storageService.saveSmartShuffleTaste(_smartShuffleTaste));
    _markQueueChanged();
    notifyListeners();
    if (isSmartShuffle) await smartShuffle();
  }

  /// What the server says was heard within the cooldown on any device, for [_smartShufflePicks]. Fetched
  /// before each batch of picks; when the server cannot say, the picks go by this device's own record.
  List<({String id, DateTime at})> _heardElsewhere = const [];

  Future<void> _fetchHeardElsewhere() async {
    if (isolatedPlaylist case final playlist?) {
      await _isolated!
          .refreshRecord(playlist)
          .timeout(const Duration(seconds: 3), onTimeout: () {});
      return;
    }
    try {
      _heardElsewhere = await _subsonicService
          .getRecentlyHeard(
              DateTime.now().subtract(RecommendationService.heardCooldown))
          .timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint(
          '[SmartShuffle] recently heard unavailable, using this device only: $e');
      _heardElsewhere = const [];
    }
  }

  SmartMix _smartMix = SmartMix.all;
  SmartMix get smartMix => _smartMix;

  static SmartMix _mixNamed(String? name) =>
      SmartMix.values.asNameMap()[name] ?? SmartMix.all;

  /// Whether the kids' mix can be offered: it needs the server's song scores.
  bool get kidsMixAvailable => _songScores?.available ?? false;

  /// Whether Smart Shuffle may pick [song] now. A filter that applies (the kids' mix, the car) lets through
  /// only songs whose scores pass it: a song without scores is never taken for safe.
  bool _mayPick(Song song) {
    final kids = _smartMix == SmartMix.kids;
    final car = _contexts.contains('car');
    if (!kids && !car) return true;
    final score = _songScores?[song.id];
    if (score == null) return false;
    return (!kids || score.forKids) && (!car || score.carSafe);
  }

  /// Starts Smart Shuffle: a queue picked from the library by what the user finishes and skips, mixed with
  /// songs not heard yet, and topped up as it runs low. A song already playing goes on, with the picks after it.
  /// [mix] chooses the songs it draws from; without it the current mix goes on. A queue played from an isolated
  /// playlist picks from that playlist, by the record within it, unless [wholeLibrary] (the library's button).
  Future<void> smartShuffle({SmartMix? mix, bool wholeLibrary = false}) async {
    if (mix != null) _smartMix = mix;
    if (wholeLibrary) _setQueueSource(null);
    await Future.wait([
      if (_songScores case final scores?) scores.refresh(),
      if (_isolated case final isolated?) isolated.refresh(),
    ]).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    await _fetchHeardElsewhere();
    final current = _isPlayingRadio ? null : _currentSong;
    final reasons = <String, PickReason>{};
    final picks = _smartShufflePicks(_smartShuffleBatch,
        startingQueue: true, reasons: reasons)
      ..removeWhere((s) => s.id == current?.id);
    reasons.remove(current?.id);
    if (picks.isEmpty) return;
    _refill = QueueRefill.smartShuffle;
    // The current song plays on, and why it came with it.
    if (_pickReasons[current?.id] case final reason?) {
      reasons[current!.id] = reason;
    }
    _pickReasons = reasons;
    if (current != null) {
      _shuffleHistory.clear();
      await _replaceUpcoming(picks);
      return;
    }
    await playSong(picks.first,
        playlist: picks, startIndex: 0, keepRefill: true);
  }

  /// Makes [upcoming] the queue after the current song, which keeps playing where it is. The gapless source
  /// is edited around the playing item rather than rebuilt: setting a new source restarts the song. Edits run
  /// one at a time: two interleaved (a quick double click on shuffle) leave the source out of step with the queue.
  Future<void> _replaceUpcoming(List<Song> upcoming) =>
      _upcomingEdit = _upcomingEdit
          .catchError((_) {})
          .then((_) => _replaceUpcomingNow(upcoming));
  Future<void> _upcomingEdit = Future.value();

  Future<void> _replaceUpcomingNow(List<Song> upcoming) async {
    final current = _currentSong!;
    final source = _isRenderingRemotely ? null : _concatenatingSource;
    final built = source == null
        ? const <AudioSource>[]
        : await Future.wait(upcoming.map(_buildAudioSourceForSong));
    if (_currentSong?.id != current.id) {
      debugPrint('[Player] The song changed while the new queue was built; '
          'the queue is left as it was');
      return;
    }
    final at = _currentIndex;
    _queue = [current, ...upcoming];
    _currentIndex = 0;
    notifyListeners();
    _saveQueueState();
    if (_upnpService.isConnected && upcoming.isNotEmpty) {
      _queueNextSongForUpnp(upcoming.first).catchError((_) {});
    }
    if (source == null || !identical(source, _concatenatingSource)) return;
    await source.removeRange(at + 1, source.length);
    await source.removeRange(0, at);
    await source.addAll(built);
  }

  /// Ends Smart Shuffle: the queue stays and plays out, without new picks added.
  void stopSmartShuffle() {
    if (_refill != QueueRefill.smartShuffle) return;
    _refill = QueueRefill.none;
    notifyListeners();
    _saveQueueState();
  }

  /// Picks that leave out the songs heard lately, played or skipped (RecommendationService.recentlyHeard), and for
  /// a refill the queue itself. A queue being replaced is not left out: after a whole-library shuffle it holds every
  /// song. Only when too few songs are left (everything has been heard within the cooldown) do heard songs come
  /// back, as many as needed, those heard longest ago first. Within an isolated playlist the picks are its songs,
  /// by its own record ([_playlistCandidates]); elsewhere its songs are left out unless starred. In
  /// [exclusiveLiked] mode the picks are liked songs only, in random order, the heard ones included.
  List<Song> _smartShufflePicks(int count,
      {bool startingQueue = false, Map<String, PickReason>? reasons}) {
    final rec = _recommendationService;
    final playlist = isolatedPlaylist;
    final List<String> heard;
    final List<Song> candidates;
    final ListenOutcomes Function(Song) outcomes;
    if (playlist != null) {
      (candidates, heard, outcomes) = _playlistCandidates(playlist);
    } else {
      heard =
          rec?.recentlyHeard(elsewhere: _heardElsewhere) ?? const <String>[];
      candidates = [
        for (final s in _libraryProvider?.cachedAllSongs ?? const <Song>[])
          if (_mayPick(s) && !_heldForItsPlaylist(s)) s
      ];
      outcomes = rec?.listenOutcomes ??
          (s) => (completes: s.completeCount ?? 0, skips: s.skipCount ?? 0);
    }
    final exclusive = _exclusiveLiked;
    final pool = exclusive
        ? [
            for (final s in candidates)
              if (s.starred == true || (s.playCount ?? 0) > exclusivePlays) s
          ]
        : candidates;
    // Without the week's rest a few dozen liked songs would run out if the songs already played stayed out.
    final queued = exclusive ? _queue.skip(max(0, _currentIndex)) : _queue;
    var picked = <String, PickReason>{};
    List<Song> pick(int keepOut) => _smartShuffle.pick(
          pool,
          count,
          exclude: {
            if (!startingQueue) ...queued.map((s) => s.id),
            ...heard.take(keepOut),
          },
          outcomes: outcomes,
          recentArtists: startingQueue
              ? const []
              : [
                  for (final s in _queue
                      .skip(max(0, _queue.length - SmartShuffle.artistGap)))
                    s.knownArtist
                ],
          reasons: picked = {},
          taste: exclusive ? SmartShuffle.neutralTaste : _smartShuffleTaste,
          // The first import is dated by the whole library, not by the songs a filter or a playlist leaves.
          libraryStart: SmartShuffle.libraryStartOf(
              _libraryProvider?.cachedAllSongs ?? const <Song>[]),
        );
    var keepOut = exclusive ? 0 : heard.length;
    var picks = pick(keepOut);
    while (picks.length < count && keepOut > 0) {
      keepOut = max(0, keepOut - (count - picks.length));
      picks = pick(keepOut);
    }
    reasons?.addAll(picked);
    return picks;
  }

  /// Smart Shuffle's candidates within isolated [playlist]: its songs, each with the playlist's plays and like in
  /// place of the user's plays and star; those heard from it within the cooldown, newest first; and their
  /// outcomes there.
  (List<Song>, List<String>, ListenOutcomes Function(Song)) _playlistCandidates(
      String playlist) {
    final record = _isolated!.recordOf(playlist);
    final songs = _isolated!.songsOf(playlist);
    final since =
        DateTime.now().subtract(RecommendationService.heardCooldown);
    final heard = [
      for (final r in record.values)
        if (r.lastHeard case final at? when at.isAfter(since)) r
    ]..sort((a, b) => b.lastHeard!.compareTo(a.lastHeard!));
    return (
      [
        for (final s in _libraryProvider?.cachedAllSongs ?? const <Song>[])
          if (songs.contains(s.id) && _mayPick(s))
            s.copyWith(
                starred: record[s.id]?.liked ?? false,
                playCount: record[s.id]?.plays ?? 0)
      ],
      [for (final r in heard) r.songId],
      (s) => (
            completes: record[s.id]?.completes ?? 0,
            skips: record[s.id]?.skips ?? 0
          ),
    );
  }

  Future<void> skipPrevious() async {
    if (_jukeboxService.enabled) {
      await _jukeboxService.skipPrevious(_subsonicService);
      return;
    }
    if (_position.inSeconds > 3) {
      // Back from the last fifth of the song is to hear it again: what was heard is a listen of its own.
      if (_currentSong case final song?
          when _position >= _lengthOf(song) * 0.8 &&
              _lengthOf(song) > Duration.zero) {
        _listenAgain(song);
      }
      await seek(Duration.zero);
      return;
    }

    _leavingUnjudged = true;

    if (_concatenatingSource != null && !_isRenderingRemotely) {
      if (_shuffleEnabled && _shuffleHistory.isNotEmpty) {
        final prevId = _shuffleHistory.removeLast();
        final prev = _queue.indexWhere((s) => s.id == prevId);
        if (prev != -1) {
          await _seekToIndex(Duration.zero, prev);
          return;
        }
      }
      if (_currentIndex > 0) {
        await _seekToIndex(Duration.zero, _currentIndex - 1);
      } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
        await _seekToIndex(Duration.zero, _queue.length - 1);
      } else {
        _leavingUnjudged = false;
        await seek(Duration.zero);
      }
      return;
    }

    if (_shuffleEnabled && _shuffleHistory.isNotEmpty) {
      final prevId = _shuffleHistory.removeLast();
      final prev = _queue.indexWhere((s) => s.id == prevId);
      if (prev != -1) await skipToIndex(prev);
    } else if (_currentIndex > 0) {
      await skipToIndex(_currentIndex - 1);
    } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      if (_queue.length == 1) {
        _leavingUnjudged = false;
        await seek(Duration.zero);
        await play();
      } else {
        await skipToIndex(_queue.length - 1);
      }
    } else {
      _leavingUnjudged = false;
      await seek(Duration.zero);
    }
  }

  @override
  Future<void> skipToIndex(int index) async {
    if (index >= 0 && index < _queue.length) {
      if (_concatenatingSource != null && !_isRenderingRemotely) {
        await _seekToIndex(Duration.zero, index);
      } else {
        await playSong(_queue[index],
            playlist: _queue, startIndex: index, keepRefill: true);
      }
      _checkAndRefillAutoQueue().catchError((_) {});
    }
  }

  void toggleShuffle({bool? forceValue}) {
    _shuffleEnabled = forceValue ?? !_shuffleEnabled;
    _shuffleHistory.clear();
    // A refilling queue keeps its order, which has songs already played before the current one (see skipNext).
    if (_shuffleEnabled &&
        !_isRadioQueue &&
        _queue.length > 1 &&
        _currentSong != null) {
      final upcoming = List.of(_queue)
        ..shuffle()
        ..remove(_currentSong);
      _replaceUpcoming(upcoming).catchError((e) {
        debugPrint('Error shuffling the queue: $e');
      });
    }
    _storageService.saveShuffleMode(_shuffleEnabled);
    _markQueueChanged();
    notifyListeners();
    _updateAllServices();
  }

  ShuffleState get shuffleState => isSmartShuffle
      ? ShuffleState.smart
      : _shuffleEnabled
          ? ShuffleState.shuffle
          : ShuffleState.off;

  /// The shuffle button: off, then shuffle (the current queue), then Smart Shuffle (a new queue of picks), then off
  /// again, with Smart Shuffle stopped and its queue left to play out in order.
  Future<void> cycleShuffle() async {
    switch (shuffleState) {
      case ShuffleState.off:
        toggleShuffle(forceValue: true);
      case ShuffleState.shuffle:
        toggleShuffle(forceValue: false);
        await smartShuffle(mix: SmartMix.all);
      case ShuffleState.smart:
        if (_shuffleEnabled) toggleShuffle(forceValue: false);
        stopSmartShuffle();
    }
  }

  void setRepeatModeIndex(int? idx) {
    if (idx != null && idx >= 0 && idx < RepeatMode.values.length) {
      setRepeatMode(RepeatMode.values[idx]);
    }
  }

  void _applyRepeatModeToAudioPlayer() {
    switch (_repeatMode) {
      case RepeatMode.off:
        _audioPlayer.setLoopMode(LoopMode.off);
        break;
      case RepeatMode.all:
        _audioPlayer.setLoopMode(LoopMode.all);
        break;
      case RepeatMode.one:
        _audioPlayer.setLoopMode(LoopMode.one);
        break;
    }
  }

  void setRepeatMode(RepeatMode mode) {
    _repeatMode = mode;
    _applyRepeatModeToAudioPlayer();
    _storageService.saveRepeatMode(_repeatMode.index);
    _markQueueChanged();

    notifyListeners();
    _updateAllServices();
  }

  void toggleRepeat() {
    final nextMode = switch (_repeatMode) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };

    setRepeatMode(nextMode);
  }

  void toggleGaplessPlayback() {
    _gaplessEnabled = !_gaplessEnabled;
    _storageService.saveGaplessPlayback(_gaplessEnabled);
    notifyListeners();
  }

  void addToQueue(Song song) {
    _queue.add(song);
    notifyListeners();
  }

  Future<void> addToQueueNext(Song song) async {
    final insertIndex = _currentIndex + 1;
    if (insertIndex < _queue.length) {
      _queue.insert(insertIndex, song);
    } else {
      _queue.add(song);
    }
    if (_concatenatingSource != null) {
      try {
        final audioSource = await _buildAudioSourceForSong(song);
        if (insertIndex < _concatenatingSource!.length) {
          _concatenatingSource!.insert(insertIndex, audioSource);
        } else {
          _concatenatingSource!.add(audioSource);
        }
      } catch (e) {
        debugPrint('Error adding to concatenating source: $e');
      }
    }
    notifyListeners();
  }

  Future<void> addAllToQueue(Iterable<Song> songs) async {
    final newSongs = songs.toList();
    _queue.addAll(newSongs);
    if (_concatenatingSource != null) {
      for (final song in newSongs) {
        try {
          final source = await _buildAudioSourceForSong(song);
          _concatenatingSource!.add(source);
        } catch (e) {
          debugPrint('Error adding to concatenating source: $e');
        }
      }
    }
    notifyListeners();
  }

  void removeFromQueue(int index) {
    if (index >= 0 && index < _queue.length) {
      _queue.removeAt(index);
      if (_concatenatingSource != null &&
          index < _concatenatingSource!.length) {
        try {
          _concatenatingSource!.removeAt(index);
        } catch (e) {
          debugPrint('Error removing from concatenating source: $e');
        }
      }
      if (_queue.isEmpty) {
        _currentIndex = -1;
        _currentSong = null;
        _audioPlayer.stop();
        _isPlaying = false;
        _position = Duration.zero;
      } else if (index < _currentIndex) {
        _currentIndex--;
      } else if (index == _currentIndex && _queue.isNotEmpty) {
        if (_currentIndex >= _queue.length) {
          _currentIndex = _queue.length - 1;
        }
        if (_queue.isNotEmpty) {
          playSong(
            _queue[_currentIndex],
            playlist: _queue,
            startIndex: _currentIndex,
            keepRefill: true,
          );
        }
      }
      _saveQueueState();
      notifyListeners();
    }
  }

  bool _isGeneratingSimilarSongs = false;
  bool get isGeneratingSimilarSongs => _isGeneratingSimilarSongs;

  Future<int> generateSimilarSongs({Song? seedSong}) async {
    if (_isGeneratingSimilarSongs) return 0;
    final song = seedSong ?? _currentSong ?? (_queue.isNotEmpty ? _queue.first : null);
    if (song == null) return 0;

    _isGeneratingSimilarSongs = true;
    notifyListeners();

    final prevLength = _queue.length;
    try {
      await _fetchAndQueueRadioTracks(song, isRefill: true);
    } catch (e) {
      debugPrint('[Player] generateSimilarSongs failed: $e');
    } finally {
      _isGeneratingSimilarSongs = false;
      notifyListeners();
    }
    return _queue.length - prevLength;
  }

  void clearQueue() {
    _queue.clear();
    _currentIndex = -1;
    _currentSong = null;
    _concatenatingSource = null;
    try {
      _discordRpcService.clearPresence();
    } catch (_) {}
    _clearPersistedQueue();
    _audioHandler.clearNowPlaying();
    _audioPlayer.stop();
    _isPlaying = false;
    _position = Duration.zero;
    notifyListeners();
    _updateAndroidAuto();
  }

  Future<void> resetForServerSwitch() async {
    _stopFade();
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _jukeboxPollTimer?.cancel();
    _jukeboxPollTimer = null;

    if (_castService.isConnected) {
      try {
        await _castService.stop();
      } catch (_) {}
    }
    if (_upnpService.isConnected) {
      try {
        await _upnpService.stop();
      } catch (_) {}
    }

    _audioHandler.clearNowPlaying();
    try {
      await _audioPlayer.stop();
    } catch (_) {}

    _queue.clear();
    _currentIndex = -1;
    _currentSong = null;
    _concatenatingSource = null;
    _resolvedArtworkUrl = null;
    _currentRadioStation = null;
    _isPlayingRadio = false;
    _isPlaying = false;
    _position = Duration.zero;
    _duration = Duration.zero;

    try {
      _discordRpcService.clearPresence();
    } catch (_) {}

    _clearPersistedQueue();
    notifyListeners();
    _updateAndroidAuto();
  }

  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < newIndex) {
      newIndex -= 1;
    }

    final song = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, song);

    if (_concatenatingSource != null) {
      try {
        _concatenatingSource!.move(oldIndex, newIndex);
      } catch (e) {
        debugPrint('Error moving in concatenating source: $e');
      }
    }

    if (oldIndex == _currentIndex) {
      _currentIndex = newIndex;
    } else if (oldIndex < _currentIndex && newIndex >= _currentIndex) {
      _currentIndex -= 1;
    } else if (oldIndex > _currentIndex && newIndex <= _currentIndex) {
      _currentIndex += 1;
    }

    notifyListeners();
    _saveQueueState();
  }

  double get lastNonZeroVolume => _lastNonZeroVolume;

  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if (clamped > 0.0) {
      _lastNonZeroVolume = clamped;
    }
    _volume = clamped;
    final upnp = !_castService.isConnected && _upnpService.isConnected;
    if (upnp) {
      // Before any await: a key press straight after a tap has to step from
      // the tapped value, and be sent after it, or it undoes the tap.
      final percent = (_volume * 100).round();
      _audioHandler.updateRemoteVolume(percent);
      _requestUpnpVolume(percent);
    }
    await _storageService.saveVolume(_volume);

    if (_castService.isConnected) {
      await _castService.setVolume(_volume);
    } else if (!_upnpService.isConnected) {
      await _applyReplayGain(_currentSong);
    }
    notifyListeners();
  }

  Future<void> toggleMute() async {
    if (_volume > 0.0) {
      _lastNonZeroVolume = _volume;
      await setVolume(0.0);
    } else {
      await setVolume(_lastNonZeroVolume > 0.0 ? _lastNonZeroVolume : 1.0);
    }
  }

  /// Hardware volume keys can fire faster than a SetVolume round trip, so
  /// presses are coalesced rather than dropped while one is in flight.
  late final LatestValueWriter _upnpVolumeWriter = LatestValueWriter(
    // A value queued for one renderer must not land on the next one if the
    // user switches mid-burst; nor should the old renderer's read-back.
    write: (volume) async {
      if (!_isUpnpVolumeTarget) {
        debugPrint('UPnP: dropping volume $volume queued for a renderer that '
            'is no longer connected');
        return;
      }
      await _upnpService.setVolume(volume);
    },
    readBack: () async {
      if (_isUpnpVolumeTarget) {
        final actual = await _upnpService.refreshVolume();
        if (_isUpnpVolumeTarget) return actual;
      }
      // Switched renderer mid-burst. The poll sync was held off while this
      // ran, so resync to what connect() read from the new one, or the next
      // key press would step from the old renderer's level.
      return _upnpService.volume;
    },
    onSettled: (actual) {
      if (_castService.isConnected || !_upnpService.isConnected) return;
      if (actual != _upnpVolumeRequested) {
        debugPrint('UPnP: renderer settled at volume $actual '
            '(last asked for $_upnpVolumeRequested)');
      }
      _volume = actual / 100.0;
      _audioHandler.updateRemoteVolume(actual);
      notifyListeners();
    },
  );

  void _onRemoteVolumeChange(int volume) {
    if (_castService.isConnected) {
      _castService.setVolume(volume / 100.0);
    } else if (_upnpService.isConnected) {
      _volume = (volume / 100.0).clamp(0.0, 1.0);
      notifyListeners();
      _requestUpnpVolume(volume);
    }
  }

  String? _upnpVolumeTarget;
  int? _upnpVolumeRequested;

  bool get _isUpnpVolumeTarget =>
      _upnpService.connectedDevice?.location == _upnpVolumeTarget;

  void _requestUpnpVolume(int volume) {
    _upnpVolumeTarget = _upnpService.connectedDevice?.location;
    _upnpVolumeRequested = volume;
    _upnpVolumeWriter.request(volume);
  }

  Future<AudioSource> _buildAudioSourceForSong(Song song) async {
    if (song.isLocal == true && song.path != null) {
      return AudioSource.uri(Uri.file(song.path!));
    }
    final offlinePath = _offlineService.getLocalPath(song.id);
    if (offlinePath != null) {
      return AudioSource.uri(Uri.file(offlinePath));
    }
    if (_subsonicService.isYoutube) {
      final ytSource = await _subsonicService.getYoutubeAudioSource(song);
      if (ytSource != null) return ytSource;
    }

    final maxBitRate =
        _transcodingService.enabled ? _transcodingService.currentBitRate : null;
    final format =
        _transcodingService.enabled ? _transcodingService.format : null;
    final url = _subsonicService.getStreamUrl(song.id,
        maxBitRate: maxBitRate, format: format);
    if (_transcodingService.enabled && !_gaplessEnabled) {
      final cacheDir = await getTemporaryDirectory();
      final cacheFile = File(
        '${cacheDir.path}/musly_stream_${song.id.hashCode}.tmp',
      );

      return LockCachingAudioSource(
        Uri.parse(url),
        cacheFile: cacheFile,
        tag: song.id,
      );
    } else {
      return AudioSource.uri(
        Uri.parse(url),
        tag: song.id,
      );
    }
  }

  Future<void> _buildAndSetConcatenatingSource(
      {required int initialIndex}) async {
    final children = await Future.wait(_queue.map(_buildAudioSourceForSong));
    _concatenatingSource = ConcatenatingAudioSource(children: children);
    await _audioPlayer.setAudioSource(
      _concatenatingSource!,
      initialIndex: initialIndex,
      preload: true,
    );
  }

  Future<void> _prepareCurrentSong() async {
    if (_currentSong == null) return;
    if (_jukeboxService.enabled) return;
    // Loading a source reports position 0 to the position listener, which
    // overwrites _position before the seek below could use it.
    final resumeAt = _position;
    try {
      if (_subsonicService.isYoutube && _currentSong!.isLocal != true) {
        final ytSource =
            await _subsonicService.getYoutubeAudioSource(_currentSong!);
        if (ytSource != null) {
          await _audioPlayer.setAudioSource(ytSource);
          if (resumeAt.inMilliseconds > 0) {
            await _audioPlayer.seek(resumeAt);
          }
          _localSourceStale = false;
          return;
        }
      }
      if (_gaplessEnabled && _queue.isNotEmpty) {
        await _buildAndSetConcatenatingSource(initialIndex: _currentIndex);
      } else {
        final String playUrl;
        if (_currentSong!.isLocal == true && _currentSong!.path != null) {
          playUrl = Uri.file(_currentSong!.path!).toString();
        } else {
          final offlinePath = _offlineService.getLocalPath(_currentSong!.id);
          if (offlinePath != null) {
            playUrl = 'file://$offlinePath';
          } else {
            playUrl =
                await _subsonicService.resolveStreamUrlAsync(_currentSong!);
          }
        }
        if (_currentSong!.isLocal == true ||
            _offlineService.getLocalPath(_currentSong!.id) != null) {
          await _audioPlayer.setUrl(playUrl);
        } else {
          if (_transcodingService.enabled) {
            final cacheDir = await getTemporaryDirectory();
            final cacheFile = File(
              '${cacheDir.path}/musly_stream_${_currentSong!.id.hashCode}.tmp',
            );

            await _audioPlayer.setAudioSource(
              LockCachingAudioSource(
                Uri.parse(playUrl),
                cacheFile: cacheFile,
                tag: _currentSong!.id,
              ),
            );
          } else {
            await _audioPlayer.setAudioSource(
              AudioSource.uri(
                Uri.parse(playUrl),
                tag: _currentSong!.id,
              ),
            );
          }
        }
      }

      if (resumeAt.inMilliseconds > 0) {
        _position = resumeAt;
        await _audioPlayer.seek(resumeAt);
      }
      _localSourceStale = false;
    } catch (e) {
      debugPrint('Error preparing current song after restore: $e');
    }
  }

  /// The queue position last asked of the player, until it gets there. A move to any other position is the
  /// player's own: the song before it ended, or failed to load and was passed over.
  int? _requestedIndex;

  Future<void> _seekToIndex(Duration position, int index) {
    if (index != _currentIndex) _requestedIndex = index;
    return _audioPlayer.seek(position, index: index);
  }

  Future<void> _onCurrentIndexChanged(int newIndex) async {
    if (newIndex < 0 || newIndex >= _queue.length) return;
    if (newIndex == _currentIndex) return;

    debugPrint(
        '[Player] â­ Track changed by index: $newIndex "${_queue[newIndex].title}"');

    if (_sleepTimerEndCurrentSong) {
      _doSleepTimerStop();
      return;
    }

    final requested = newIndex == _requestedIndex;
    _requestedIndex = null;
    // The player moving on by itself from a song heard under a second did not reach its end: the song failed to
    // load (iOS passes over such an item), and leaving it is no verdict on it.
    if (!requested && _trackedHeard < const Duration(seconds: 1)) {
      _leavingUnjudged = true;
    }

    retireCurrentTrack();

    if (_autoDjService.shouldAddSongs(newIndex, _queue.length)) {
      await _addAutoDjSongs();
    }

    await adoptTrackAt(newIndex);
  }

  /// Retire the outgoing track: submit its completion scrobble and record the
  /// play against recommendations.
  ///
  /// Split out of [_onCurrentIndexChanged] so the UPnP renderer's own
  /// auto-advance can run it too. That path used to skip this entirely, so a
  /// DLNA session scrobbled only its very first track.
  @visibleForTesting
  void retireCurrentTrack() {
    if (_trackedSong?.id != _currentSong?.id) return;
    _scrobbleTrackedListen();
  }

  /// Adopt [newIndex] as the current track and run every side effect a track
  /// change owes, whichever transport drove it: artwork invalidation and
  /// re-resolution, scrobble tracking, the "now playing" scrobble, ReplayGain,
  /// and the service / media-session updates.
  ///
  /// Local playback reaches this through [_onCurrentIndexChanged]; the UPnP
  /// renderer reaches it when it gaplessly auto-advances. Keeping one
  /// implementation is the point — the UPnP path previously reimplemented the
  /// transition and performed only the media-session update.
  @visibleForTesting
  Future<void> adoptTrackAt(int newIndex) async {
    if (newIndex < 0 || newIndex >= _queue.length) return;

    _isCrossfadingOut = false;
    _currentIndex = newIndex;
    _currentSong = _queue[_currentIndex];
    // With the new song, before any await: listeners notified meanwhile (the position ticks) would otherwise
    // see the new song with the old song's leave unrecorded, and judge it by a stale position.
    _resetScrobbleTracking(_currentSong!);
    _lastPreloadedSongId = null;
    _position = Duration.zero;
    if (_currentSong?.duration != null) {
      _duration = Duration(seconds: _currentSong!.duration!);
    } else {
      _duration = Duration.zero;
    }
    _resolvedArtworkUrl = null;

    if (_currentSong != null) {
      await _applyReplayGain(_currentSong);
    }

    notifyListeners();
    _saveQueueState();

    if (_currentSong!.isLocal != true) {
      if (_offlineService.isOfflineMode) {
        _offlineService.queueScrobble(_currentSong!.id, submission: false);
      } else {
        _subsonicService
            .scrobble(_currentSong!.id, submission: false)
            .catchError((e) {
          _offlineService.queueScrobble(_currentSong!.id, submission: false);
        });
      }
    }

    await _refreshArtworkUrl();

    _updateAllServices();
    _updateAndroidAuto();
  }

  /// The Linux audio backend (just_audio_media_kit, playing through mpv) applies its volume cubically, a
  /// loudness curve for the slider. A ReplayGain factor handed to it as is would come out cubed: -6 dB as -18.
  @visibleForTesting
  static bool volumeIsCubic = !kIsWeb && Platform.isLinux;

  /// The player volume for [song]: the slider, and the ReplayGain factor so that it comes out as the gain asked
  /// for (on a cubic backend, its cube root).
  double getEffectiveVolumeForSong(Song? song) {
    final replayGainMultiplier = _replayGainService.calculateVolumeMultiplier(
      trackGain: song?.replayGainTrackGain,
      albumGain: song?.replayGainAlbumGain,
      trackPeak: song?.replayGainTrackPeak,
      albumPeak: song?.replayGainAlbumPeak,
    );
    final factor = volumeIsCubic
        ? pow(replayGainMultiplier, 1 / 3).toDouble()
        : replayGainMultiplier;
    return (_volume * factor).clamp(0.0, 1.0);
  }

  Future<void> _applyReplayGain(Song? song) async {
    if (_isRenderingRemotely ||
        _castService.isConnected ||
        _upnpService.isConnected) {
      return;
    }

    await _replayGainService.initialize();

    // initialize() above is awaited, so two rapid transitions can reach this
    // line out of order and leave an outgoing track's gain as the last write.
    // The gain belongs to [song]; if something else is playing by now, the
    // transition that overtook us has already applied its own.
    if (song != null && _currentSong != null && _currentSong?.id != song.id) {
      return;
    }

    final effectiveVolume = getEffectiveVolumeForSong(song ?? _currentSong);
    await _audioPlayer.setVolume(effectiveVolume);
  }

  Future<void> refreshReplayGain() async {
    await _applyReplayGain(_currentSong);
    notifyListeners();
  }

  ReplayGainService get replayGainService => _replayGainService;
  CrossfadeService get crossfadeService => _crossfadeService;

  bool _isCrossfadingOut = false;

  void _checkCrossfade(Duration position) {
    if (!_crossfadeService.isEnabled ||
        _duration == Duration.zero ||
        _isRenderingRemotely) {
      return;
    }
    final crossfadeSec = _crossfadeService.getCrossfadeSeconds();
    if (crossfadeSec <= 0) {
      return;
    }
    final threshold = _duration - Duration(seconds: crossfadeSec);
    if (position >= threshold && !_isCrossfadingOut && _isPlaying && hasNext) {
      _startCrossfadeAttenuation(crossfadeSec);
    }
  }

  void _startCrossfadeAttenuation(int crossfadeSec) {
    _isCrossfadingOut = true;
    final steps = (crossfadeSec * 4).clamp(4, 40);
    final stepDurationMs = (crossfadeSec * 1000) ~/ steps;
    final currentVol = _audioPlayer.volume;
    final volStep = currentVol / steps;
    var step = 0;

    Timer.periodic(Duration(milliseconds: stepDurationMs), (timer) {
      if (!_isCrossfadingOut || !_isPlaying || step >= steps) {
        timer.cancel();
        _isCrossfadingOut = false;
        return;
      }
      step++;
      final newVol = (currentVol - (volStep * step)).clamp(0.0, 1.0);
      _audioPlayer.setVolume(newVol).catchError((_) {});
    });
  }

  /// The queue's copies of a song carry its starred flag, and the queue is what a restart restores, so a
  /// star is written into them and the queue saved locally. Not marked as a queue change: nothing played,
  /// and a restored queue must not be pushed over another device's for a star.
  void _setStarred(String songId, bool starred) {
    if (_currentSong?.id == songId) {
      _currentSong = _currentSong!.copyWith(starred: starred);
    }
    for (var i = 0; i < _queue.length; i++) {
      if (_queue[i].id == songId) {
        _queue[i] = _queue[i].copyWith(starred: starred);
      }
    }
    notifyListeners();
    unawaited(_saveQueueStateImmediate());
  }

  /// Puts the server's current copy of a song in place of the queue's copies after its tags were edited, and
  /// republishes the lock screen's details when it is the current song.
  void replaceSong(Song song) => _replaceSongs({song.id: song});

  /// The queue keeps copies of its songs, saved with it and restored at launch, so tags fixed on the server reach
  /// those copies only from here: each copy whose tags differ from the library's song takes it.
  void takeLibraryTags(List<Song> library) {
    final byId = {for (final s in library) s.id: s};
    final changed = <String, Song>{};
    for (final queued in [..._queue, if (_currentSong != null) _currentSong!]) {
      final fresh = byId[queued.id];
      if (fresh != null && !queued.isLocal && !_sameTags(queued, fresh)) {
        changed[fresh.id] = fresh;
      }
    }
    if (changed.isNotEmpty) _replaceSongs(changed);
  }

  static bool _sameTags(Song a, Song b) =>
      a.title == b.title &&
      a.artist == b.artist &&
      a.album == b.album &&
      a.albumId == b.albumId &&
      a.artistId == b.artistId &&
      a.genre == b.genre &&
      a.year == b.year &&
      a.track == b.track &&
      a.coverArt == b.coverArt &&
      a.replayGainTrackGain == b.replayGainTrackGain &&
      a.replayGainAlbumGain == b.replayGainAlbumGain &&
      a.replayGainTrackPeak == b.replayGainTrackPeak &&
      a.replayGainAlbumPeak == b.replayGainAlbumPeak;

  void _replaceSongs(Map<String, Song> songs) {
    final current = songs[_currentSong?.id];
    if (current != null) _currentSong = current;
    var inQueue = false;
    for (var i = 0; i < _queue.length; i++) {
      final fresh = songs[_queue[i].id];
      if (fresh != null) {
        _queue[i] = fresh;
        inQueue = true;
      }
    }
    if (current == null && !inQueue) return;
    notifyListeners();
    unawaited(_saveQueueStateImmediate());
    if (current != null) {
      _updateAndroidAuto();
      _updateAllServices();
      unawaited(_applyReplayGain(current));
    }
  }

  /// The queue's copy of the current song's star can be stale: a queue restored at launch, or another
  /// device starred it since. The server's answer replaces it when it differs from the copy the check
  /// started from. A tap made meanwhile is kept: the server answered from before the tap, so it either equals
  /// that copy and is ignored, or already agrees with the tap. The star is set by id, so an answer that comes
  /// after the song was left corrects that song, never the one now playing.
  Future<void> refreshCurrentStar() async {
    final song = _currentSong;
    if (song == null || song.isLocal || _offlineService.isOfflineMode) return;
    final starred = await _subsonicService.serverStarred(song.id);
    if (starred != null && starred != (song.starred == true)) {
      _setStarred(song.id, starred);
    }
  }

  Future<void> toggleFavorite() async {
    if (_currentSong == null) return;
    if (isolatedPlaylist case final playlist?) {
      try {
        await _isolated!.like(playlist, _currentSong!.id, !currentLiked);
      } catch (e) {
        debugPrint('Error toggling the like in playlist $playlist: $e');
      }
      return;
    }

    final isStarred = _currentSong!.starred == true;

    final newSong = _currentSong!.copyWith(starred: !isStarred);
    _setStarred(newSong.id, !isStarred);

    try {
      if (isStarred) {
        await _subsonicService.unstar(id: newSong.id);
      } else {
        await _subsonicService.star(id: newSong.id);
        await _offlineService.autoDownloadIfEnabled(
            newSong, _subsonicService, _libraryProvider);
      }
      _libraryProvider?.loadStarred();
    } catch (e) {
      debugPrint('Error toggling favorite: $e');
      _setStarred(newSong.id, isStarred);
    }
  }

  Future<void> toggleFavoriteForSong(Song song) async {
    final isStarred = song.starred == true;
    try {
      if (isStarred) {
        await _subsonicService.unstar(id: song.id);
      } else {
        await _subsonicService.star(id: song.id);
        await _offlineService.autoDownloadIfEnabled(
            song, _subsonicService, _libraryProvider);
      }
      _libraryProvider?.loadStarred();
      _setStarred(song.id, !isStarred);
    } catch (e) {
      debugPrint('Error toggling favorite for song: $e');
    }
  }

  Future<void> setRating(String songId, int rating) async {
    if (_currentSong?.id != songId) return;

    final previousRating = _currentSong?.userRating;
    _currentSong = _currentSong?.copyWith(userRating: rating);
    notifyListeners();

    try {
      await _subsonicService.setRating(songId, rating);
    } catch (e) {
      _currentSong = _currentSong?.copyWith(userRating: previousRating);
      notifyListeners();
      rethrow;
    }
  }

  Future<void> reactivateAudioSession() async {
    if (_currentSong != null) {
      _updateAllServices();
    }

    if (Platform.isIOS) {
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);

        await Future.delayed(const Duration(milliseconds: 100));

        if (_currentSong != null && !_audioPlayer.playing) {
          debugPrint(
              '[Player] iOS: Resuming playback after audio session reactivation (song: ${_currentSong!.title})');
          await _audioPlayer.play();
          _isPlaying = true;
          notifyListeners();
          _updateAllServices();
        }
      } catch (e) {
        debugPrint('[Player] iOS: Error reactivating audio session: $e');
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sleepTimer?.cancel();
    _sleepTimerFadeTimer?.cancel();
    _sleepTimerFadePeriodicTimer?.cancel();

    _saveQueueStateImmediate();
    _persistDebounceTimer?.cancel();
    _queueSyncTimer?.cancel();
    _stallTimer?.cancel();
    _jukeboxPollTimer?.cancel();
    _jukeboxService.removeListener(_onJukeboxEnabledChanged);
    _subsonicService.route.removeListener(_onRouteChanged);

    _windowsPositionTimer?.cancel();
    _castService.removeListener(_onCastStateChanged);
    _upnpService.removeListener(_onUpnpStateChanged);
    if (_upnpService.onRendererLost == _onUpnpRendererLost) {
      _upnpService.onRendererLost = null;
    }

    _audioPlayer.stop().catchError((_) {});
    _audioPlayer.dispose().catchError((_) {});

    _audioHandler.customAction('dispose').catchError((e) {
      debugPrint('Error disposing audio handler: $e');
    });

    try {
      _windowsService.dispose();
    } catch (_) {}

    try {
      _discordRpcService.shutdown();
    } catch (_) {}
    _playerStateSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _currentIndexSub?.cancel();
    _positionController.close();

    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  String _discordStateText() {
    switch (_discordRpcStateStyle) {
      case 'song_title':
        return _currentSong?.title ?? 'Unknown Song';
      case 'app_name':
        return 'Musly';
      case 'artist':
      default:
        return _currentSong?.artist ?? 'Unknown Artist';
    }
  }

  String? _lastDiscordSongId;
  bool? _lastDiscordIsPlaying;
  String? _lastDiscordStateText;
  int _lastDiscordSeekPosMs = -1;

  void _updateDiscordRpc({bool force = false}) {
    try {
      if (_currentSong == null) {
        if (_lastDiscordSongId != null) {
          _discordRpcService.clearPresence();
          _lastDiscordSongId = null;
          _lastDiscordIsPlaying = null;
          _lastDiscordStateText = null;
          _lastDiscordSeekPosMs = -1;
        }
        return;
      }

      final stateText = _discordStateText();
      final posMs = _position.inMilliseconds;
      final bool seekJumped = (_lastDiscordSeekPosMs - posMs).abs() > 3000;

      if (!force &&
          _lastDiscordSongId == _currentSong!.id &&
          _lastDiscordIsPlaying == _isPlaying &&
          _lastDiscordStateText == stateText &&
          !seekJumped) {
        return;
      }

      _lastDiscordSongId = _currentSong!.id;
      _lastDiscordIsPlaying = _isPlaying;
      _lastDiscordStateText = stateText;
      _lastDiscordSeekPosMs = posMs;

      if (!_isPlaying) {
        _discordRpcService.updatePresence(
          state: stateText,
          details: _currentSong!.title,
          largeImageKey: 'musly_logo',
          largeImageText: _currentSong!.album ?? 'Musly',
          smallImageKey: 'musly_logo',
          smallImageText: 'Paused',
          startTime: null,
          endTime: null,
        );
      } else {
        final int now = DateTime.now().millisecondsSinceEpoch;
        final int startTimestamp = now - posMs;
        final int? endTimestamp = _duration.inMilliseconds > 0
            ? startTimestamp + _duration.inMilliseconds
            : null;

        _discordRpcService.updatePresence(
          state: stateText,
          details: _currentSong!.title,
          largeImageKey: 'musly_logo',
          largeImageText: _currentSong!.album ?? 'Musly',
          smallImageKey: 'musly_logo',
          smallImageText: 'Playing',
          startTime: startTimestamp,
          endTime: endTimestamp,
        );
      }
    } catch (_) {}
  }

  Future<void> setDiscordRpcEnabled(bool enabled) async {
    try {
      await _discordRpcService.setEnabled(enabled);
      if (enabled) {
        _updateDiscordRpc();
      }
    } catch (_) {}
  }

  bool get discordRpcEnabled => _discordRpcService.enabled;

  String _discordRpcStateStyle = 'artist';

  Future<void> loadDiscordRpcStateStyle() async {
    _discordRpcStateStyle = await _storageService.getDiscordRpcStateStyle();
  }

  Future<void> setDiscordRpcStateStyle(String style) async {
    _discordRpcStateStyle = style;
    await _storageService.saveDiscordRpcStateStyle(style);
    _updateDiscordRpc();
    notifyListeners();
  }

  String get discordRpcStateStyle => _discordRpcStateStyle;

  bool _castWasConnected = false;
  bool _castWasPlaying = false;

  void _onCastStateChanged() {
    final connected = _castService.isConnected;

    if (connected && !_castWasConnected) {
      _castWasConnected = true;
      _castWasPlaying = false;
      if (_audioPlayer.playing) _audioPlayer.pause();
      final vol = _castService.mediaState.volume;
      if (vol >= 0) {
        _volume = vol.clamp(0.0, 1.0);
      }
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: (_volume * 100).round().clamp(0, 100),
      );
      if (_currentSong != null) {
        final song = _currentSong!;
        final currentPos = _position;
        _currentSong = null;
        playSong(song, initialPosition: currentPos, keepRefill: true);
      }
      return;
    }

    if (!connected && _castWasConnected) {
      _castWasConnected = false;
      _castWasPlaying = false;
      _isPlaying = false;
      _audioHandler.setRemotePlayback(isRemote: false);
      notifyListeners();
      _updateAndroidAuto();
      return;
    }

    if (!connected) return;

    final pos = _castService.mediaState.position;
    final dur = _castService.mediaState.duration;
    final playing = _castService.mediaState.isPlaying;
    final isIdleFinished =
        _castService.mediaState.playerState == CastMediaPlayerState.idle &&
            _castService.mediaState.idleReason ==
                GoogleCastMediaIdleReason.finished;

    if (_castWasPlaying && isIdleFinished) {
      debugPrint(
        'Cast: Track ended naturally (pos=${pos.inSeconds}s, dur=${dur.inSeconds}s) â€” advancing',
      );
      _castWasPlaying = false;
      _onSongComplete()
          .catchError((e) => debugPrint('[Player] _onSongComplete error: $e'));
      return;
    }

    _castWasPlaying = playing;

    bool changed = false;

    if ((_position - pos).abs() > const Duration(milliseconds: 500)) {
      _position = pos;
      changed = true;
    }
    if (dur != Duration.zero && dur != _duration) {
      _duration = dur;
      changed = true;
    }
    if (playing != _isPlaying) {
      _isPlaying = playing;
      changed = true;
    }

    final vol = _castService.mediaState.volume;
    if ((_volume - vol).abs() > 0.005) {
      _volume = vol.clamp(0.0, 1.0);
      changed = true;
      _audioHandler.updateRemoteVolume((_volume * 100).round().clamp(0, 100));
    }

    if (changed) {
      _positionController.add(_position);
      notifyListeners();
      _updateAndroidAuto();
    }
  }

  bool _upnpWasConnected = false;
  bool _upnpWasPlaying = false;

  /// Set while the local player still holds whatever it had before a renderer
  /// took over; it does not follow the queue while remote. A local play()
  /// reloads the current song at [_position] instead of resuming that.
  bool _localSourceStale = false;

  @visibleForTesting
  bool get localSourceStale => _localSourceStale;

  /// Canonical URIs of the track the renderer is playing and the one pre-queued
  /// via SetNextAVTransportURI. Canonical because renderers echo URIs back with
  /// different escaping than we sent â€” see [UpnpService.canonicalUri].
  /// Identifies the most recent remote switch so slower in-flight ones can
  /// detect they were overtaken.
  int _remoteSwitchGeneration = 0;

  String? _currentUpnpTrackUrl;
  String? _nextUpnpTrackUrl;

  final bool _isA2dpAudioActive = false;

  Future<void> _queueNextSongForUpnp(Song nextSong) async {
    if (!_upnpService.isConnected) return;
    try {
      final nextUrl = nextSong.isLocal == true && nextSong.path != null
          ? Uri.file(nextSong.path!).toString()
          : await _subsonicService.resolveStreamUrlAsync(nextSong);
      final mimeType = nextSong.contentType ??
          UpnpService.mimeTypeFromSuffix(nextSong.suffix);
      await _upnpService.setNextUri(
        url: nextUrl,
        title: nextSong.title,
        artist: nextSong.artist ?? 'Unknown Artist',
        album: nextSong.album,
        albumArtUrl: nextSong.coverArt != null
            ? _subsonicService.getCoverArtUrl(nextSong.coverArt, size: 800)
            : null,
        durationSecs: nextSong.duration,
        contentType: mimeType,
      );
      // Lets the poll recognise a genuine gapless auto-advance.
      _nextUpnpTrackUrl = UpnpService.canonicalUri(nextUrl);
    } catch (e) {
      debugPrint('UPnP: Failed to set next URI: $e');
    }
  }

  void _onUpnpStateChanged() {
    final connected = _upnpService.isConnected;

    if (connected && !_upnpWasConnected) {
      _upnpWasConnected = true;
      _upnpWasPlaying = false;
      if (_audioPlayer.playing) _audioPlayer.pause();
      _localSourceStale = true;
      final vol = _upnpService.volume;

      if (vol >= 0) _volume = vol / 100.0;
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: vol >= 0 ? vol : 50,
      );
      if (_currentSong != null) {
        final song = _currentSong!;
        _currentSong = null;
        playSong(song, keepRefill: true);
      }
      return;
    }

    if (!connected && _upnpWasConnected) {
      _upnpWasConnected = false;
      _upnpWasPlaying = false;
      _currentUpnpTrackUrl = null;
      _nextUpnpTrackUrl = null;
      _isPlaying = false;

      _audioHandler.setRemotePlayback(isRemote: false);
      notifyListeners();
      _updateAndroidAuto();
      return;
    }

    if (!connected) return;

    // With the poll suspended, the transport state held by UpnpService is from
    // before the pause, or the optimistic value from a Play; neither is a
    // reading. Taking it as one stopped an idle resume half way. Only the
    // volume (from SetVolume replies) is current.
    if (_upnpService.pollingSuspended) {
      if (_syncRendererVolume()) notifyListeners();
      return;
    }

    final pos = _upnpService.rendererPosition;
    final dur = _upnpService.rendererDuration;
    final playing = _upnpService.isRendererPlaying;
    final rendererState = _upnpService.rendererState;

    final isStoppedOrNoMedia =
        rendererState == 'STOPPED' || rendererState == 'NO_MEDIA_PRESENT';
    if (_upnpWasPlaying && isStoppedOrNoMedia) {
      debugPrint(
          'UPnP: Track ended/stopped on renderer (pos=${pos.inSeconds}s, dur=${dur.inSeconds}s, state=$rendererState) â€” advancing');
      _upnpWasPlaying = false;
      _onSongComplete()
          .catchError((e) => debugPrint('[Player] _onSongComplete error: $e'));
      return;
    }

    // Follow a gapless auto-advance on the renderer.
    //
    // This used to compare a decoded URI against an undecoded one â€” never equal
    // â€” and respond to any difference with a blind `_currentIndex++`, which
    // walked the UI up the queue a track per second while the speaker stayed
    // put. Now only the transition we actually queued via
    // SetNextAVTransportURI is accepted; anything else is left alone.
    final rendererUri = _upnpService.currentTrackUri;
    if (rendererUri != null && rendererUri.isNotEmpty) {
      final canonical = UpnpService.canonicalUri(rendererUri);
      final isNext = _nextUpnpTrackUrl != null &&
          canonical == _nextUpnpTrackUrl &&
          _currentIndex + 1 < _queue.length;

      if (isNext) {
        debugPrint('UPnP: renderer auto-advanced to queued next track '
            'â€” following to index ${_currentIndex + 1}');
        final nextIndex = _currentIndex + 1;
        _upnpWasPlaying = playing;
        // Renderer-side bookkeeping stays here; everything the transition owes
        // (scrobbles, artwork, ReplayGain, services) is shared with local
        // playback via retireCurrentTrack/adoptTrackAt so the two cannot drift.
        _currentUpnpTrackUrl = canonical;
        _nextUpnpTrackUrl = null;
        retireCurrentTrack();
        // adoptTrackAt assigns the new index and song synchronously, then
        // awaits artwork and ReplayGain — which can take seconds on a cold
        // cache. Pre-queueing the *following* track must not wait behind that:
        // gapless playback depends on the renderer receiving
        // SetNextAVTransportURI well before the current track ends. Queue it
        // here, off the synchronous prefix, and let the rest settle after.
        adoptTrackAt(nextIndex).catchError((e) {
          debugPrint('[Player] UPnP adoptTrackAt error: $e');
        });
        if (nextIndex + 1 < _queue.length) {
          _queueNextSongForUpnp(_queue[nextIndex + 1]).catchError((_) {});
        }
        _checkAndRefillAutoQueue().catchError((_) {});
        return;
      }

      if (_currentUpnpTrackUrl != null && canonical != _currentUpnpTrackUrl) {
        // Another controller, or a switch of ours still in flight. Never guess.
        debugPrint('UPnP: renderer on an unrecognised track â€” leaving queue '
            'position alone (was index $_currentIndex)');
      }
    }

    _upnpWasPlaying = playing;

    bool changed = false;

    if ((_position - pos).abs() > const Duration(milliseconds: 500)) {
      _position = pos;
      changed = true;
    }
    if (dur != Duration.zero && dur != _duration) {
      _duration = dur;
      changed = true;
    }
    if (playing != _isPlaying) {
      _isPlaying = playing;
      changed = true;
    }

    if (_syncRendererVolume()) changed = true;

    if (changed) {
      _positionController.add(_position);
      notifyListeners();
      _updateAndroidAuto();
    }
  }

  /// Takes up the renderer's volume unless a write of ours is in flight.
  /// True if it changed.
  bool _syncRendererVolume() {
    final vol = _upnpService.volume;
    if (vol < 0 || _upnpVolumeWriter.busy) return false;
    final normalized = vol / 100.0;
    if ((_volume - normalized).abs() <= 0.005) return false;
    debugPrint('UPnP: player volume synced to renderer volume $vol');
    _volume = normalized;
    _audioHandler.updateRemoteVolume(vol);
    return true;
  }

  Future<void> _onUpnpRendererLost() async {
    final lastPosition = _position;
    final lastSong = _currentSong;

    debugPrint(
      'UPnP: renderer lost â€” A2DP audio active: $_isA2dpAudioActive, '
      'last position: ${lastPosition.inSeconds}s, song: "${lastSong?.title}"',
    );

    if (lastSong == null) return;

    final playUrl = lastSong.isLocal == true && lastSong.path != null
        ? Uri.file(lastSong.path!).toString()
        : _offlineService.getPlayableUrl(lastSong, _subsonicService);

    _isLoading = true;
    notifyListeners();

    try {
      await _audioPlayer.setUrl(playUrl);
      _position = lastPosition;
      await _audioPlayer.seek(lastPosition);
      _localSourceStale = false;
    } catch (e) {
      debugPrint('UPnP fallback: failed to reload local player: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
      _updateAndroidAuto();
    }
  }
}
