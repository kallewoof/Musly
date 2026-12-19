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
import 'package:musly/widgets/now_playing/smart_mix_menu.dart';
import 'package:provider/provider.dart';

import '../bootstrap.dart';
import '../test_helpers.dart';

class _Player extends PlayerProvider {
  _Player()
      : super(SubsonicService(), StorageService(), FakeCastService(),
            UpnpService(), MuslyAudioHandler(), JukeboxService(), TranscodingService());

  bool scores = true;
  final started = <SmartMix?>[];

  @override
  bool get kidsMixAvailable => scores;

  @override
  Future<void> smartShuffle({SmartMix? mix, bool wholeLibrary = false}) async =>
      started.add(mix);
}

void main() {
  initializeTestEnvironment();

  late _Player player;

  setUp(() => player = _Player());
  tearDown(() => player.dispose());

  Future<void> openMenu(WidgetTester tester) async {
    await tester.pumpWidget(ChangeNotifierProvider<PlayerProvider>.value(
      value: player,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
              builder: (context) => TextButton(
                  onPressed: () => showSmartMixMenu(context),
                  child: const Text('open'))),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  // RD: the menu starts Smart Shuffle without the mix chosen, so choosing Kids plays the whole library.
  testWidgets("choosing Kids starts Smart Shuffle with the kids' mix",
      (tester) async {
    await openMenu(tester);

    await tester.tap(find.byKey(const ValueKey('smart-mix-kids')));
    await tester.pumpAndSettle();

    expect(player.started, [SmartMix.kids]);
  });

  // RD: Kids is offered without scores, so choosing it starts a mix with nothing to draw from, and nothing plays.
  testWidgets('Kids cannot be chosen without song scores', (tester) async {
    player.scores = false;
    await openMenu(tester);

    await tester.tap(find.byKey(const ValueKey('smart-mix-kids')));
    await tester.pumpAndSettle();

    expect(player.started, isEmpty);
  });
}
