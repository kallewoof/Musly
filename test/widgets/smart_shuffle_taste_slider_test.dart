import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/l10n/app_localizations.dart';
import 'package:musly/providers/player_provider.dart';
import 'package:musly/services/audio_handler.dart';
import 'package:musly/services/jukebox_service.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/transcoding_service.dart';
import 'package:musly/services/upnp_service.dart';
import 'package:musly/widgets/now_playing/smart_shuffle_taste_slider.dart';
import 'package:provider/provider.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

class _Player extends PlayerProvider {
  _Player()
      : super(
            SubsonicService(),
            StorageService(),
            FakeCastService(),
            UpnpService(),
            MuslyAudioHandler(),
            JukeboxService(),
            TranscodingService());

  double? tasteSet;
  bool exclusive = false;

  @override
  bool get exclusiveLiked => exclusive;

  @override
  Future<void> setExclusiveLiked(bool on) async {
    exclusive = on;
    notifyListeners();
  }

  @override
  Future<void> setSmartShuffleTaste(double taste) async => tasteSet = taste;
}

void main() {
  initializeTestEnvironment();

  // Built outside the tests' fake time, where the player's own timer would be left pending.
  late _Player player;
  setUp(() => player = _Player());

  Future<void> pumpSlider(WidgetTester tester) async {
    await tester.pumpWidget(ChangeNotifierProvider<PlayerProvider>.value(
      value: player,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(
            body: SizedBox(
                width: 320,
                child: SmartShuffleTasteSlider(color: Colors.grey))),
      ),
    ));
    await tester.pump();
  }

  /// Drags the slider past its right end and holds it there for [held].
  Future<TestGesture> holdRight(WidgetTester tester, Duration held) async {
    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(Slider)));
    await gesture.moveBy(const Offset(400, 0));
    await tester.pump();
    await tester.pump(held);
    return gesture;
  }

  // RD: the timer starts on the first touch, or survives letting go, so an ordinary drag to Favourites (or a
  // moment's rest there) drops the player into Exclusive Liked mode; or it never fires, and the mode is out of reach.
  testWidgets(
      'held at its right end for three seconds the slider gives way to Exclusive Liked',
      (tester) async {
    await pumpSlider(tester);
    final brief = await holdRight(tester, const Duration(milliseconds: 2500));
    await brief.up();
    await tester.pump(const Duration(seconds: 3));
    expect(player.exclusive, isFalse);
    expect(player.tasteSet, 1.0);

    final held = await holdRight(tester, const Duration(seconds: 3));
    expect(player.exclusive, isTrue);
    await held.up();
    await tester.pump();
    expect(find.byType(Slider), findsNothing);
    expect(find.text('Exclusive Liked'), findsOneWidget);
  });

  // RD: the timer is not cancelled when the drag moves back from the end, so pulling to Favourites, then back to
  // the middle and holding there, enters the mode.
  testWidgets('a drag that leaves the right end in time does not unhinge it',
      (tester) async {
    await pumpSlider(tester);
    final gesture = await holdRight(tester, const Duration(seconds: 2));
    await gesture.moveBy(const Offset(-500, 0));
    await tester.pump(const Duration(seconds: 2));
    expect(player.exclusive, isFalse);
    await gesture.up();
  });

  // RD: the badge offers no way back, so once unhinged the slider stays gone and Smart Shuffle is stuck playing
  // the same few dozen songs.
  testWidgets('tapping the badge brings the slider back', (tester) async {
    player.exclusive = true;
    await pumpSlider(tester);

    await tester.tap(find.byKey(const ValueKey('exclusive-liked-badge')));
    await tester.pump();

    expect(player.exclusive, isFalse);
    expect(find.byType(Slider), findsOneWidget);
  });
}
