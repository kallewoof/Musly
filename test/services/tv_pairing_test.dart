import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:musly/services/tv_pairing.dart';

void main() {
  const login = PairedLogin(
    serverUrl: 'https://music.example.com',
    lanUrl: 'http://nas.local:4533',
    username: 'user',
    password: 'secret',
    useLegacyAuth: true,
    allowSelfSignedCertificates: true,
    serverFamily: 'subsonic',
  );

  late List<PairedLogin> received;
  late String? Function(PairedLogin) answer;
  late TvPairingReceiver receiver;

  setUp(() {
    received = [];
    answer = (_) => null;
    receiver = TvPairingReceiver(
      signIn: (l) async {
        received.add(l);
        return answer(l);
      },
      address: () async => '127.0.0.1',
    );
  });

  tearDown(() => receiver.stop());

  // RD: a field of the login is dropped on its way to the TV, so the TV signs in without the LAN address (always
  // through the tunnel) or with the wrong authentication, and the phone is told it worked.
  test('the TV receives the phone\'s login, every field of it', () async {
    final link = (await receiver.start())!;

    expect(await sendLogin(link, login), isNull);

    expect(received, hasLength(1));
    expect(received.single.toJson(), login.toJson());
  });

  // RD: the receiver opens whatever arrives, so any device on the network can sign the TV into an account of its
  // choosing without having seen the code.
  test('refuses a login not sealed with the key the TV shows', () async {
    final link = (await receiver.start())!;
    final other = PairingLink(link.host, List.filled(PairingLink.keyLength, 7));

    expect(await sendLogin(other, login), isNotNull);

    expect(received, isEmpty);
  });

  // RD: the TV keeps listening once signed in, so the code, still valid, can later sign it into another account.
  test('stops listening once signed in', () async {
    final link = (await receiver.start())!;
    expect(await sendLogin(link, login), isNull);

    expect(await sendLogin(link, login), isNotNull);
    expect(received, hasLength(1));
  });

  // RD: a refused sign-in is reported to the phone as done, or ends the listening, so a mistyped server on the
  // phone leaves the TV unsigned while the phone says it worked, or needs the code shown again.
  test("passes a refused sign-in back to the phone, and waits for another try",
      () async {
    final link = (await receiver.start())!;
    answer = (_) => 'wrong password';

    expect(await sendLogin(link, login), contains('wrong password'));

    answer = (_) => null;
    expect(await sendLogin(link, login), isNull);
  });

  // RD: signing in replaces the screen showing the code, whose going away stops the receiver before it answers, so
  // the phone reports a failure for a TV that signed in.
  test('answers the phone although the receiver is stopped during the sign-in',
      () async {
    final link = (await receiver.start())!;
    answer = (_) {
      receiver.stop();
      return null;
    };

    expect(await sendLogin(link, login), isNull);
  });

  // RD: the link the TV draws is not the one the phone reads (a renamed parameter, an encoding of the key), so
  // every scan opens Musly and does nothing.
  test('the link the TV shows is read back as given, whole or as a path', () {
    final link = PairingLink('192.168.1.13:40000',
        List<int>.generate(PairingLink.keyLength, (i) => i));

    final read = PairingLink.parse(link.uri)!;
    expect(read.host, link.host);
    expect(read.key, link.key);

    final asPath = PairingLink.parse(
        Uri.parse('/pair?${link.uri.query}'))!;
    expect(asPath.key, link.key);

    expect(
        PairingLink.parse(link.uri.replace(queryParameters: {
          'h': link.host,
          'k': base64Url.encode([1, 2, 3]),
        })),
        isNull,
        reason: 'a short key');
  });

  // RD: a login with an empty password is signed in with blanks, so the TV shows a server error instead of the
  // phone being told what it sent was incomplete.
  test('refuses a login without a password', () {
    expect(
        () => PairedLogin.fromJson({...login.toJson(), 'password': ''}),
        throwsFormatException);
  });
}
