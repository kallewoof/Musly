# Fork: Musly for unimouse

This branch (`unimouse`) is upstream Musly ([dddevid/Musly](https://github.com/dddevid/Musly), remote `upstream`)
plus the changes that make it the client of the unimouse super-project's navidrome build. `master` stays
upstream's. The changes rely on that server's OpenSubsonic extensions (`unimouse*`, `indexBasedQueue`,
`playbackReport`, `apiKeyAuthentication`) and fall back to upstream behaviour on other servers.

**Base:** upstream `master` at `d451615` (2026-11-09, "Merge pull request #287"). Fork commits: `git log
--oneline upstream/master..unimouse`.

## What the fork changes, by area

Each area lists its commits (oldest first). "Risk" is where a rebase meets upstream's own changes.

### Build, tooling and tests
- `.githooks/` pre-commit and commit-msg (private strings, `flutter analyze`, coverage floor in
  `coverage_floor.txt`, live-server tests): `52a813a`, `ed012f0`, `1cd8432`, `49b03ae`, and the floor raises
  `5deac03`, `0579aa7`, `91938b0`, `a44d320`, `1c2e1b4`, `5741d3f`, `b345da9`, `7e6beea`.
- Tests: a temp directory per test file `a3e30f2`; generic fixtures `942de1d`; the live LRCLIB test dropped
  `9e0d0f9`.
- iOS: our own bundle id and signing team, Swift Package Manager for plugins: `9740dd8`, `ed7f450`, `c85b3f4`.
- Linux/Windows sqflite FFI `e5b7da9`; macOS plain HTTP to the LAN address `5429d50`.
- `packages/just_audio_media_kit/` vendored (2.1.0) and patched so a damaged frame is not fatal: `f3c07ad`.
- Risk: `pubspec.yaml`/`pubspec.lock`, `ios/` project files, `test/bootstrap.dart`.

### Server connection and accounts (`subsonic_service.dart`, `auth_provider.dart`, `storage_service.dart`)
- Per-install client name and User-Agent `4fbf025`; LAN or public address re-decided as the network changes
  `8ee13ad`, the LAN band `c650db0`, `eab27ff`, the LAN address on login and in settings `62afa26`.
- Stars kept while offline `0967ca7`, per account `0c13416`; review fixes `1d1e4f9`.
- Keychain: a locked keychain no longer signs out, URL scheme added `3d13902`; the auth log `e497146`; profiles
  for one server `39253a4`; a password kept aside while the keychain failed `bd07628`; navigation after a
  server switch `0f15cd6`.
- Risk: high in `subsonic_service.dart`, `auth_provider.dart` and `settings_server_tab.dart`, which upstream also
  edits (offline mode sooner, profile-switch race).

### Play queue sync (`play_queue_sync.dart`, `startup_queue_adopter.dart`)
- The queue through the server `ec788d8`, saved on close `29b3e0e`, with its shuffle, refill and reasons
  `dad1b37`, the repeat mode `ffc1014`; a fresh start adopts it `151f400`; pushes serialized `cb87195`; state
  kept under the server's limit `1437e9d`; an adopted song counts as heard up to its position `c8a71a4`.

### Player and listening (`player_provider.dart`, `playback_reporter.dart`)
- Playback reported to the server `ee49803`; listen verdicts `3ae9911`, `8479012`, `88fa111`, `4f4f7a5`,
  `57cb94f`, `e10ecda`; plays however a song is left `85dbdb3`; loops on repeat `fbb2cab`; Back from the last
  fifth `db3b58d`; a restored song counts its position `0198447`.
- Robustness: stars and position across a restart `7946959`; damaged files and stalls `6ef2a4e`, `2477740`,
  `b38f54f`, `7969e56`; media session `9d816a8`; iOS volume slider `213f0c0`; ReplayGain `3513377`, `cfeb05e`;
  tags fixed on the server reach the saved queue `479c28b`; a song queued twice `b8e2c39`.
- Risk: highest. `player_provider.dart` is the fork's largest change, and upstream edits it too (seeking on long
  streams, pitch, queue removal, renderer reload).

### Smart Shuffle and recommendations (`smart_shuffle.dart`, `recommendation_service.dart`)
- Smart Shuffle `c4f5f9e`, the shuffle button's three states `3ab576d`, `4e8cafe`, `ee79cf2`; heard songs left
  out `fb959af`, `67cb883`, `611553e`; the slider `0f3ca4c`, `28a128e`, `560c6b8`; kept across a restart
  `7a8865c`; "why" `58863e4`, `c1e502b`, `c50bfcb`; server counts in the scores `c327ee0`; songs without tags
  `ca68728`; song scores for the car and the kids' mix `f84b582`.

### Features of our own
- Library Shuffle button `efcfc13`; search fixes `08899be`, `47e3349`; tag editing `a13b40b`; song info sheet
  `2fc4e82`, `1af1b77`, `0fe4cce`; taste map `9b64f41`; unknown albums off the home rows `027d869`; iOS
  lock-screen star `3f21a00`; star shown for the current song `b2e6cce`; like here `5e222e5`, `927fa1a`.
- The update prompt off (upstream's releases would replace this build) `874e785`.
- Risk: `now_playing_screen.dart`, `desktop_player_bar.dart`, `playback_controls.dart`, `song_options_modal.dart`,
  `library_screen.dart`, `home_screen.dart`, and `lib/l10n/app_en.arb` (append-only for us; regenerate the Dart).

### Known overlap with upstream
- `e84a1fc` (space in a text field types a space) and upstream `9858261` (#280) fix the same thing.
