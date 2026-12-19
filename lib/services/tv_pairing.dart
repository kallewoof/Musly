import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

/// Signing a TV in from a phone. The TV shows a QR code of a [PairingLink]: where it listens on the LAN, and a
/// one-time key. The phone's camera opens the link in Musly, which seals its own login with the key and posts it
/// to the TV ([sendLogin]); the TV ([TvPairingReceiver]) opens it and signs in with it. Only a phone that saw the
/// code can sign the TV in, and the password crosses the LAN encrypted.

/// The login a phone hands a TV: the phone's own.
class PairedLogin {
  const PairedLogin({
    required this.serverUrl,
    this.lanUrl,
    required this.username,
    required this.password,
    this.useLegacyAuth = false,
    this.allowSelfSignedCertificates = false,
    this.serverFamily = 'subsonic',
  });

  final String serverUrl;
  final String? lanUrl;
  final String username;
  final String password;
  final bool useLegacyAuth;
  final bool allowSelfSignedCertificates;
  final String serverFamily;

  Map<String, Object?> toJson() => {
        'serverUrl': serverUrl,
        'lanUrl': lanUrl,
        'username': username,
        'password': password,
        'useLegacyAuth': useLegacyAuth,
        'allowSelfSignedCertificates': allowSelfSignedCertificates,
        'serverFamily': serverFamily,
      };

  /// Refuses a login without a server, username or password rather than signing in with blanks.
  factory PairedLogin.fromJson(Map<String, dynamic> json) {
    String required(String key) => switch (json[key]) {
          final String v when v.isNotEmpty => v,
          _ => throw FormatException('the login sent has no $key'),
        };
    return PairedLogin(
      serverUrl: required('serverUrl'),
      lanUrl: json['lanUrl'] as String?,
      username: required('username'),
      password: required('password'),
      useLegacyAuth: json['useLegacyAuth'] == true,
      allowSelfSignedCertificates: json['allowSelfSignedCertificates'] == true,
      serverFamily: json['serverFamily'] as String? ?? 'subsonic',
    );
  }
}

/// What a TV's QR code holds: `musly://pair?h=<address:port>&k=<key>`.
class PairingLink {
  PairingLink(this.host, this.key);

  /// The TV's address and port on the LAN.
  final String host;

  /// The one-time key, [keyLength] bytes.
  final List<int> key;

  static const keyLength = 32;

  Uri get uri => Uri(
      scheme: 'musly',
      host: 'pair',
      queryParameters: {'h': host, 'k': base64Url.encode(key)});

  /// The link in [uri], or null when it is not one. The app may be handed the whole link or only its path.
  static PairingLink? parse(Uri uri) {
    final isPair = (uri.scheme == 'musly' && uri.host == 'pair') ||
        uri.path == '/pair' ||
        uri.path == 'pair';
    if (!isPair) return null;
    final host = uri.queryParameters['h'];
    final k = uri.queryParameters['k'];
    if (host == null || host.isEmpty || k == null) return null;
    final List<int> key;
    try {
      key = base64Url.decode(k);
    } on FormatException {
      return null;
    }
    if (key.length != keyLength) return null;
    return PairingLink(host, key);
  }
}

final _aes = AesGcm.with256bits();

/// Bound into the seal, so a box made for anything else does not open as a login.
final _aad = utf8.encode('musly-pair-1');

/// [login] sealed with [key], as the text posted to the TV.
@visibleForTesting
Future<String> seal(PairedLogin login, List<int> key) async {
  final box = await _aes.encrypt(utf8.encode(jsonEncode(login.toJson())),
      secretKey: SecretKey(key), aad: _aad);
  return base64.encode(box.concatenation());
}

/// The login sealed in [body] with [key]. Throws when it was sealed with another key or altered.
@visibleForTesting
Future<PairedLogin> unseal(String body, List<int> key) async {
  final box = SecretBox.fromConcatenation(base64.decode(body),
      nonceLength: _aes.nonceLength, macLength: _aes.macAlgorithm.macLength);
  final clear =
      await _aes.decrypt(box, secretKey: SecretKey(key), aad: _aad);
  return PairedLogin.fromJson(
      jsonDecode(utf8.decode(clear)) as Map<String, dynamic>);
}

/// Sends [login] to the TV that showed [link]. Null when the TV signed in; otherwise what went wrong.
Future<String?> sendLogin(PairingLink link, PairedLogin login,
    {Duration timeout = const Duration(seconds: 30)}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request =
        await client.postUrl(Uri.parse('http://${link.host}/pair'));
    request.headers.contentType = ContentType.text;
    request.write(await seal(login, link.key));
    final response = await request.close().timeout(timeout);
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode == HttpStatus.ok) return null;
    final error = switch (jsonDecode(body)) {
      {'error': final String e} => e,
      _ => null,
    };
    return error ?? 'the TV answered ${response.statusCode}';
  } on Object catch (e) {
    return 'the TV could not be reached ($e)';
  } finally {
    client.close(force: true);
  }
}

/// The TV's end: listens on the LAN for one phone's login while the sign-in screen shows its code.
class TvPairingReceiver {
  TvPairingReceiver({required this.signIn, Future<String?> Function()? address})
      : _address = address ?? lanAddress;

  /// Signs in with what a phone sent. Null when signed in; otherwise what went wrong, which the phone shows.
  final Future<String?> Function(PairedLogin login) signIn;
  final Future<String?> Function() _address;

  HttpServer? _server;
  bool _busy = false;
  bool _stopWhenDone = false;

  /// The largest body taken: a sealed login is a few hundred bytes.
  static const maxBody = 16 * 1024;

  /// Starts listening and returns the link to show, or null when the TV has no LAN address.
  Future<PairingLink?> start() async {
    final address = await _address();
    if (address == null) return null;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    final random = Random.secure();
    final key =
        List<int>.generate(PairingLink.keyLength, (_) => random.nextInt(256));
    server.listen((request) => _handle(request, key));
    return PairingLink('$address:${server.port}', key);
  }

  /// Stops listening. A sign-in under way finishes first and answers its phone: signing in replaces the
  /// screen showing the code, whose going away stops the receiver.
  Future<void> stop() async {
    if (_busy) {
      _stopWhenDone = true;
      return;
    }
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request, List<int> key) async {
    Future<void> answer(int status, Map<String, Object?> body) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    }

    if (request.method != 'POST' || request.uri.path != '/pair') {
      return answer(HttpStatus.notFound, {'error': 'not found'});
    }
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > maxBody) {
        return answer(
            HttpStatus.requestEntityTooLarge, {'error': 'too large'});
      }
    }
    final PairedLogin login;
    try {
      login = await unseal(utf8.decode(bytes), key);
    } on Object catch (e) {
      debugPrint('[TvPairing] refused a login not sealed with the code: $e');
      return answer(HttpStatus.forbidden,
          {'error': 'not sent from the code this TV shows; scan it again'});
    }
    if (_busy) {
      return answer(
          HttpStatus.conflict, {'error': 'the TV is signing in already'});
    }
    _busy = true;
    try {
      final error = await signIn(login);
      if (error != null) {
        return await answer(HttpStatus.unprocessableEntity, {'error': error});
      }
      await answer(HttpStatus.ok, {'ok': true});
      _stopWhenDone = true;
    } finally {
      _busy = false;
      if (_stopWhenDone) await stop();
    }
  }

  /// This device's IPv4 address on the LAN, preferring the private ranges a home network uses; null when none.
  static Future<String?> lanAddress() async {
    final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    final addresses = [
      for (final i in interfaces)
        for (final a in i.addresses) a.address
    ];
    bool private(String a) =>
        a.startsWith('192.168.') ||
        a.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(a);
    return addresses.where(private).firstOrNull ?? addresses.firstOrNull;
  }
}
