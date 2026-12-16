import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/models/server_config.dart';
import 'package:musly/providers/auth_provider.dart';
import 'package:musly/services/auth_log.dart';
import 'package:musly/services/storage_service.dart';
import 'package:musly/services/subsonic_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bootstrap.dart';
import '../fake_keychain.dart';
import '../fake_queue_server.dart';

/// Starting with a saved login: connecting to the server, and what the sign-in log records of it.
void main() {
  initializeTestEnvironment();

  late FakeQueueServer server;
  late Directory logDir;
  AuthProvider? auth;

  Future<List<String>> logged() async {
    await AuthLog.instance.record('-');
    return (await File('${logDir.path}/auth_log.txt').readAsLines())
        .map((l) => l.substring(l.indexOf('] ') + 2))
        .where((l) => l != '-')
        .toList();
  }

  /// A saved login for the fake server, from a session that last saw it at [version].
  Future<void> savedLogin({String? version}) async {
    final saved = ServerConfig(
        serverUrl: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: '',
        serverType: version == null ? null : 'navidrome',
        serverVersion: version);
    SharedPreferences.setMockInitialValues({
      'server_config': jsonEncode(saved.toJson()),
      'secrets_first_unlock': true,
    });
    final storage = StorageService();
    await storage.init();
    storage
      ..secureStorage = FakeKeychain({'server_pwd_active': 'secret'})
      ..unlockedOnlyStorage = FakeKeychain()
      ..keychainHasAccessibility = true;
  }

  setUp(() async {
    server = FakeQueueServer();
    await server.start();
    logDir = Directory.systemTemp.createTempSync('musly_auth_log_');
    AuthLog.instance.file = () async => File('${logDir.path}/auth_log.txt');
  });

  tearDown(() async {
    auth?.dispose();
    auth = null;
    AuthProvider.connectingWatchdog = const Duration(seconds: 30);
    await server.stop();
    logDir.deleteSync(recursive: true);
  });

  /// The states the app showed, in order, as a screen listening to the provider saw them.
  List<AuthState> start() {
    final shown = <AuthState>[];
    auth = AuthProvider(SubsonicService(), StorageService());
    auth!.addListener(() => shown.add(auth!.state));
    return shown;
  }

  // RD: saving the server's new version replaces the login, which the check then takes for a profile switch, so
  // the first start after a server update is signed in without telling the screen, and stays on "connecting".
  test('the first start after a server update shows signed in', () async {
    await savedLogin(version: '1.0 (old)');
    server.serverVersion = '1.1 (new)';

    final shown = start();
    await Future<void>.delayed(const Duration(milliseconds: 500));

    expect(shown.last, AuthState.authenticated);
    expect(auth!.config?.serverVersion, '1.1 (new)');
    expect((await StorageService().getServerConfig())?.serverVersion,
        '1.1 (new)');
  });

  // RD: the connection steps are not logged, so a start that hangs on "connecting" leaves nothing to explain it.
  test('logs the address, each ping and how the check ended', () async {
    await savedLogin();

    start();
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final log = await logged();
    expect(log, contains(startsWith('address: public')));
    expect(log, contains(startsWith('ping 1: answered in ')));
    expect(log.last, 'signed in');
  });

  // RD: a check that hangs is only seen when it ends, so a start stuck for good records nothing at all.
  test('logs a check still going after the watchdog time', () async {
    await savedLogin();
    server.pingDelay = const Duration(milliseconds: 600);
    AuthProvider.connectingWatchdog = const Duration(milliseconds: 200);

    start();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await logged(), contains(startsWith('still connecting after')));

    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect((await logged()).where((l) => l.startsWith('still connecting')),
        hasLength(1),
        reason: 'once, not again after the check ends');
  });

  // RD: the watchdog fires whatever the app shows by then, so leaving the connecting screen for offline mode is
  // logged as a hang that never was.
  test('logs nothing once the app left the connecting screen', () async {
    await savedLogin();
    server.pingDelay = const Duration(milliseconds: 600);
    AuthProvider.connectingWatchdog = const Duration(milliseconds: 200);

    start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    auth!.enterOfflineMode();
    await Future<void>.delayed(const Duration(milliseconds: 400));

    expect(await logged(), isNot(contains(startsWith('still connecting'))));
  });
}
