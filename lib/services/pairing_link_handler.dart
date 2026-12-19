import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import 'tv_pairing.dart';

/// The phone's end of signing a TV in: the camera opens a TV's code (`musly://pair?...`) in Musly, which asks the
/// user, then sends the TV the login this phone is signed in with.
class PairingLinkHandler with WidgetsBindingObserver {
  PairingLinkHandler(this._navigatorKey, this._auth,
      {Future<String?> Function(PairingLink, PairedLogin)? send})
      : _send = send ?? sendLogin;

  final GlobalKey<NavigatorState> _navigatorKey;
  final AuthProvider _auth;
  final Future<String?> Function(PairingLink, PairedLogin) _send;

  /// How long a link that started the app waits for the saved login to load.
  static const loginWait = Duration(seconds: 15);

  /// Takes links from now on, and the one that started the app, if any.
  void start() {
    WidgetsBinding.instance.addObserver(this);
    final initial =
        PairingLink.parse(Uri.parse(PlatformDispatcher.instance.defaultRouteName));
    if (initial != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => unawaited(handle(initial)));
    }
  }

  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async {
    final link = PairingLink.parse(routeInformation.uri);
    if (link == null) return false;
    unawaited(handle(link));
    return true;
  }

  Future<void> handle(PairingLink link) async {
    await _loginLoaded();
    final context = _navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final config = _auth.config;
    if (config == null) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.pairTvNotSignedIn)));
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.pairTvTitle),
        content: Text(l10n.pairTvBody(
            link.host.split(':').first, config.serverUrl, config.username)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            key: const ValueKey('pair-tv-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.pairTvConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final error = await _send(
        link,
        PairedLogin(
          serverUrl: config.serverUrl,
          lanUrl: config.lanUrl,
          username: config.username,
          password: config.password,
          useLegacyAuth: config.useLegacyAuth,
          allowSelfSignedCertificates: config.allowSelfSignedCertificates,
          serverFamily: config.serverFamily,
        ));
    messenger?.showSnackBar(SnackBar(
        content: Text(error == null ? l10n.pairTvDone : l10n.pairTvFailed(error))));
  }

  /// Waits, up to [loginWait], for a login still loading at launch.
  Future<void> _loginLoaded() async {
    if (_auth.config != null ||
        (_auth.state != AuthState.unknown &&
            _auth.state != AuthState.authenticating)) {
      return;
    }
    final loaded = Completer<void>();
    void check() {
      if (_auth.config != null && !loaded.isCompleted) loaded.complete();
    }

    _auth.addListener(check);
    try {
      await loaded.future.timeout(loginWait, onTimeout: () {});
    } finally {
      _auth.removeListener(check);
    }
  }
}
