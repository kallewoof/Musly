import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musly/l10n/app_localizations.dart';
import 'package:musly/models/server_config.dart';
import 'package:musly/providers/auth_provider.dart';
import 'package:musly/services/pairing_link_handler.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:musly/services/tv_pairing.dart';
import 'package:musly/widgets/auth/tv_pairing_panel.dart';

import '../bootstrap.dart';

/// An account signed in as [signedIn], recording the logins asked of it.
class _Auth extends AuthProvider {
  _Auth(this.signedIn) : super(SubsonicService(), StorageService());

  final ServerConfig? signedIn;
  final logins = <Map<String, Object?>>[];
  String? refuse;

  @override
  ServerConfig? get config => signedIn;

  @override
  AuthState get state =>
      signedIn == null ? AuthState.unauthenticated : AuthState.authenticated;

  @override
  String? get error => refuse;

  @override
  Future<bool> login({
    required String serverUrl,
    required String username,
    required String password,
    bool useLegacyAuth = false,
    bool allowSelfSignedCertificates = false,
    String? customCertificatePath,
    String? clientCertificatePath,
    String? clientCertificatePassword,
    String? profileName,
    String? lanUrl,
    String serverFamily = 'subsonic',
  }) async {
    logins.add({
      'serverUrl': serverUrl,
      'lanUrl': lanUrl,
      'username': username,
      'password': password,
      'useLegacyAuth': useLegacyAuth,
      'allowSelfSignedCertificates': allowSelfSignedCertificates,
      'serverFamily': serverFamily,
    });
    return refuse == null;
  }
}

void main() {
  initializeTestEnvironment();

  final config = ServerConfig(
    serverUrl: 'https://music.example.com',
    lanUrl: 'http://nas.local:4533',
    username: 'user',
    password: 'secret',
    useLegacyAuth: true,
  );
  final link = PairingLink(
      '192.168.1.13:40000', List<int>.filled(PairingLink.keyLength, 1));

  group('on the phone', () {
    late GlobalKey<NavigatorState> navigator;
    late List<(PairingLink, PairedLogin)> sent;

    PairingLinkHandler handlerFor(ServerConfig? signedIn) => PairingLinkHandler(
        navigator, _Auth(signedIn), send: (l, login) async {
      sent.add((l, login));
      return null;
    });

    Future<void> app(WidgetTester tester) => tester.pumpWidget(MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(),
        ));

    setUp(() {
      navigator = GlobalKey<NavigatorState>();
      sent = [];
    });

    // RD: the phone sends something other than the login it is signed in with (no LAN address, no password), or
    // sends before asking, so the TV signs in wrong, or any scanned code signs a TV in unasked.
    testWidgets('asks, then sends the TV the login this phone is signed in with',
        (tester) async {
      await app(tester);
      final handler = handlerFor(config);

      handler.handle(link);
      await tester.pumpAndSettle();
      expect(sent, isEmpty, reason: 'nothing is sent before the user agrees');

      await tester.tap(find.byKey(const ValueKey('pair-tv-confirm')));
      await tester.pumpAndSettle();

      expect(sent, hasLength(1));
      final (to, login) = sent.single;
      expect(to.host, link.host);
      expect(login.toJson(), {
        'serverUrl': config.serverUrl,
        'lanUrl': config.lanUrl,
        'username': config.username,
        'password': config.password,
        'useLegacyAuth': true,
        'allowSelfSignedCertificates': false,
        'serverFamily': 'subsonic',
      });
      expect(find.text('The TV is signed in'), findsOneWidget);
    });

    // RD: the answer to the question is not checked, so Cancel signs the TV in all the same, with this phone's
    // account, on a TV the user only meant to look at.
    testWidgets('Cancel sends nothing', (tester) async {
      await app(tester);

      handlerFor(config).handle(link);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(sent, isEmpty);
    });

    // RD: a phone that is not signed in sends an empty login, and the TV shows a server error nobody can explain.
    testWidgets('a phone not signed in sends nothing and says why',
        (tester) async {
      await app(tester);

      handlerFor(null).handle(link);
      await tester.pumpAndSettle();

      expect(sent, isEmpty);
      expect(find.textContaining('Sign in on this phone first'), findsOneWidget);
    });

    // RD: the handler claims every link the app is handed, so the app's own routes stop opening; or it lets a TV's
    // code through to the navigator, which finds no such page.
    test('takes the TV codes it is handed, and only those', () async {
      final handler = handlerFor(config);

      expect(
          await handler.didPushRouteInformation(RouteInformation(uri: link.uri)),
          isTrue);
      expect(
          await handler.didPushRouteInformation(
              RouteInformation(uri: Uri.parse('/album/1'))),
          isFalse);
    });
  });

  group('on the TV', () {
    const login = PairedLogin(
      serverUrl: 'https://music.example.com',
      lanUrl: 'http://nas.local:4533',
      username: 'user',
      password: 'secret',
      useLegacyAuth: true,
      allowSelfSignedCertificates: true,
    );

    // RD: a field of what the phone sent is left out of the sign-in, so the TV signs in without the LAN address
    // or with the wrong authentication.
    test('signs in with every field the phone sent', () async {
      final auth = _Auth(null);

      expect(await signInWithPairedLogin(auth, login), isNull);

      expect(auth.logins.single, login.toJson());
    });

    // RD: a refused sign-in is reported as done, so the phone says the TV is signed in while it shows the form.
    test("passes the server's refusal on", () async {
      final auth = _Auth(null)..refuse = 'Wrong username or password';

      expect(await signInWithPairedLogin(auth, login),
          'Wrong username or password');
    });
  });
}
