# Fork: Musly for unimouse

This branch (`unimouse`) is upstream Musly ([dddevid/Musly](https://github.com/dddevid/Musly), remote `upstream`)
plus the changes that make it the client of the unimouse super-project's navidrome build. `master` stays
upstream's. The changes rely on that server's OpenSubsonic extensions (`unimouse*`, `indexBasedQueue`,
`playbackReport`, `apiKeyAuthentication`) and fall back to upstream behaviour on other servers.

**Base:** upstream `master` at `5798661` (December 2026: v2.1.0 and its CI fixes). Fork commits: `git log
--oneline upstream/master..unimouse`.

## What the fork changes, by area

Each area lists its commits (oldest first). "Risk" is where a rebase meets upstream's own changes.

### Build, tooling and tests
- `.githooks/` pre-commit and commit-msg (private strings, `flutter analyze`, coverage floor in
  `coverage_floor.txt`, live-server tests): `64e7f2d`, `70f9aaa`, `57a920e`, `6b845f9`, and the floor raises
  `cbaa06b`, `a0bdc68`, `fc2afcf`, `76a30d7`, `45a139a`, `15cf44e`, `b6783ee`, `e88c6a2`.
- Tests: a temp directory per test file `7375d47`; generic fixtures `12011e8`; the live LRCLIB test dropped
  `18df0a6`.
- iOS: our own bundle id and signing team, Swift Package Manager for plugins: `93ea465`, `c706756`, `f7408b1`.
- iOS: the UIScene lifecycle `f8294f8`, which an app built with the iOS 27 SDK (Xcode 27) must adopt or it is
  killed at launch on iOS 27: `Info.plist` has the scene manifest (`FlutterSceneDelegate`), and `AppDelegate`
  registers the plugins from `didInitializeImplicitFlutterEngine`. Upstream has neither; Flutter migrates
  only an `AppDelegate` left as its template.
- Built and tested with Flutter 3.47.7, the version upstream's CI pins; `pubspec.lock`, `lib/l10n/` and
  `macos/Flutter/GeneratedPluginRegistrant.swift` are as that version generates them, and on a rebase they are
  regenerated rather than merged.
- The Android build on Gradle 9.5.0, AGP 9.3.1, Kotlin 2.4.20 (the JVM target in `kotlin { compilerOptions }`),
  Chaquopy 17.2.0 and flutter_displaymode 0.7.0, with every plugin compiled against the app's compileSdk
  (`android/build.gradle.kts`); it builds on Flutter 3.47.7 and on 3.50, whose Gradle plugin needs Gradle 9.3.1+
  and AGP 9. Upstream has Gradle 8.14 and AGP 8.11; on a rebase keep ours. Builds with JDK 21 (AGP 9's lint
  needs it).
- Android TV: the leanback launcher entry and its banner (`res/drawable-xhdpi/tv_banner.png`), and our own TV
  screen in place of upstream's (`tv_main_screen.dart` and its sidebar removed; `MainScreen` shows
  `lib/screens/tv/tv_home.dart` in TV mode): lists only (Playlists, Artists, Songs with Smart Shuffle first,
  Now playing), one row at a time with the remote, no artwork, no transitions, for an older TV.
- Signing a TV in from the phone (`tv_pairing.dart`): the TV's sign-in screen shows a QR code
  (`TvPairingPanel`, `qr_flutter`) of `musly://pair?h=<address:port>&k=<one-time key>`; the phone's camera opens
  it in Musly (`PairingLinkHandler`; iOS registers the scheme and `FlutterDeepLinkingEnabled` in `Info.plist`),
  which asks, then posts its own login to the TV sealed with the key (AES-GCM, `cryptography`).
- Linux/Windows sqflite FFI `9da9747`; macOS plain HTTP to the LAN address `fd8be60`.
- `packages/just_audio_media_kit/` vendored (2.1.0) and patched so a damaged frame is not fatal: `2b4728a`; and
  so removing the songs before the playing one changes its index once (`concatenatingRemoveRange`).
- `packages/audio_service/` vendored (0.18.19) and patched for the play-button claim (Features of our own).
- This file `83a1694` and the commits that update it; the lock of the packages our Flutter pins `b790762`.
- Risk: `pubspec.yaml`/`pubspec.lock`, `ios/` project files, `test/bootstrap.dart` (ours gives each test file
  its own documents directory; upstream's is the working directory, so its tests that write files there need
  the mocked directory, as `player_media_button_cold_start_test.dart` now does).

### Server connection and accounts (`subsonic_service.dart`, `auth_provider.dart`, `storage_service.dart`)
- Per-install client name and User-Agent `f2b0e4b`; LAN or public address re-decided as the network changes
  `39ff85c`, the LAN band `eb74c7a`, `bafb304`, the LAN address on login and in settings `692051f`.
- Stars kept while offline `817289c`, per account `5c6a2f6`; review fixes `6b331ee`.
- Keychain: a locked keychain no longer signs out, URL scheme added `1ce04a9`; the auth log `34e0580`; profiles
  for one server `0dc6c80`; a password kept aside while the keychain failed `fd8c342`; navigation after a
  server switch `41adfdd`.
- Risk: high in `subsonic_service.dart`, `auth_provider.dart` and `settings_server_tab.dart`, which upstream also
  edits (offline mode sooner, profile-switch race).

### Play queue sync (`play_queue_sync.dart`, `startup_queue_adopter.dart`)
- The queue through the server `0c402f7`, saved on close `cec558a`, with its shuffle, refill and reasons
  `4d8c9e7`, the repeat mode `3804be9`; a fresh start adopts it `abf73ba`; pushes serialized `4a3ccec`; state
  kept under the server's limit `43a2dac`; an adopted song counts as heard up to its position `c0e0f0e`.

### Player and listening (`player_provider.dart`, `playback_reporter.dart`)
- Playback reported to the server `e1e4268`; listen verdicts `38dedc5`, `b96aaca`, `7613f80`, `deec01f`,
  `2280605`, `57eb1b3`; plays however a song is left `59633bb`; loops on repeat `13c802f`; Back from the last
  fifth `2f89306`; a restored song counts its position `ceee694`.
- Robustness: stars and position across a restart `8936583`; damaged files and stalls `12ddf5b`, `562bfa6`,
  `4d443b6`, `2d471c0`; media session `e0b5e3c`; iOS volume slider `e30656f`; ReplayGain `f88c584`, `8f363b4`;
  tags fixed on the server reach the saved queue `c437570`; a song queued twice `402651e`.
- `play()` claims the player before asking the server for another device's queue `ac6fd37`, so upstream's
  startup handling (a pause or stop that arrives while play starts wins; a second press toggles) holds. Two of
  upstream's cold-start tests wait a bounded real time for that request.
- Risk: highest. `player_provider.dart` is the fork's largest change, and upstream edits it too (seeking on long
  streams, pitch, queue removal, renderer reload, the media-button cold start).

### Smart Shuffle and recommendations (`smart_shuffle.dart`, `recommendation_service.dart`)
- Smart Shuffle `6fd4620`, the shuffle button's three states `f2590ed`, `7e15916`, `d2bf54c`; heard songs left
  out `e9d369d`, `68a6dcc`, `4226e6c`; the slider `1982a82`, `4fa3954`, `2dbc45e`; kept across a restart
  `9ba8a76`; "why" `5c52507`, `cf153f9`, `c1f2c95`; server counts in the scores `b2ffdac`; songs without tags
  `4dd2dad`; song scores for the car and the kids' mix `6fc4a2c`.
- Exclusive Liked (the super-project's ROADMAP, W14): `PlayerProvider.exclusiveLiked`, filtering
  `_smartShufflePicks`, kept and synced with the queue state like the slider's position; the hold that unhinges
  the slider and the badge in its place in `smart_shuffle_taste_slider.dart`.

### Features of our own
- Library Shuffle button `36545a5`; search fixes `a9efaf6`, `a6ff104`; tag editing `b98ea5b`; song info sheet
  `c87a724`, `4f83d56`, `5a0bc23`; taste map `5e7a881`; unknown albums off the home rows `9746793`; iOS
  lock-screen star `112d738`; star shown for the current song `d5c3a4e`; like here `4236866`, `129a8c7`.
- iOS takes the play button when Musly comes to the front (`PlayButtonClaim`, with the native
  `ios/Runner/NowPlayingClaimPlugin.swift`, listed in `project.pbxproj`): iOS sends headphone and lock-screen
  presses to the app that last played sound and registered command handlers, so half a second of silence is
  played, and the vendored `packages/audio_service/` (0.18.19) registers its handlers from the first state
  rather than the first play (`AudioServicePlugin.m`, the `setState` handler). The playback log
  (`PlaybackLog`, `playback_log.txt` beside the sign-in log, both a `DeviceLog`) records each command and
  whether it came from the screen or the system, the audio player's states, interruptions and outputs.
- Isolated playlists (the super-project's ROADMAP, W17): `IsolatedPlaylists`; the queue's source playlist in
  `PlayerProvider` (`playSong`'s `fromPlaylist`, kept with the queue and its synced state), followed by the
  playback reporter, the scrobble, the hearts (`currentLiked`) and Smart Shuffle; the switch in the playlist
  menu.
- The update prompt off (upstream's releases would replace this build) `21ef7f0`.
- Risk: `now_playing_screen.dart`, `desktop_player_bar.dart`, `mini_player.dart`, `playback_controls.dart`,
  `song_options_modal.dart`, `playlist_options_modal.dart`, `playlist_screen.dart`, `song_tile.dart`,
  `library_screen.dart`, `home_screen.dart`, and `lib/l10n/app_en.arb` (append-only for us; regenerate the Dart,
  `704c280`; the generated files are CRLF, as upstream commits them).
- A fix to upstream's own code: the first start after a server update stayed on "connecting" (saving the
  server's new version was taken for a profile switch); with it, the sign-in log records each connection step
  `753c929` (worth offering upstream).
- A fix to upstream's own code: the right sidebar's generate-songs label shrinks instead of overflowing `d934607`
  (worth offering upstream).

### Known overlap with upstream
- Space in a text field: upstream `9858261` (#280) disables its main-screen space shortcut while a text field
  has focus, but its TV scope still catches the key; the fork's fix there remains (`33ba434`). Two space
  handlers now exist (main screen and TV scope); folding them into one is a cleanup candidate.
- Resuming at the saved position: upstream captures it before loading (`resumeAt`); the fork also restores
  `_position` after the load reports 0.

### Rebasing notes
- Resolve conflicts three-way (`merge.conflictStyle=diff3`): a side that only reformatted the base yields to
  the other. A two-way "one side contains the other" rule drops the fork's deletions.
- Keep the generated l10n files' CRLF line endings: tools that rewrite them in text mode turn every line into
  a change.
