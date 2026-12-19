import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../l10n/app_localizations.dart';
import '../../providers/auth_provider.dart';
import '../../services/tv_pairing.dart';

/// Signs the TV in with the login a phone sent. Null when signed in; otherwise what went wrong.
Future<String?> signInWithPairedLogin(
    AuthProvider auth, PairedLogin login) async {
  final ok = await auth.login(
    serverUrl: login.serverUrl,
    lanUrl: login.lanUrl,
    username: login.username,
    password: login.password,
    useLegacyAuth: login.useLegacyAuth,
    allowSelfSignedCertificates: login.allowSelfSignedCertificates,
    serverFamily: login.serverFamily,
  );
  return ok ? null : (auth.error ?? 'the server refused the sign-in');
}

/// On the TV's sign-in screen: a QR code the phone's camera opens in Musly, which signs the TV in with the
/// phone's login (tv_pairing.dart). Absent when the TV has no LAN address to be reached at.
class TvPairingPanel extends StatefulWidget {
  const TvPairingPanel({super.key});

  @override
  State<TvPairingPanel> createState() => _TvPairingPanelState();
}

class _TvPairingPanelState extends State<TvPairingPanel> {
  late final TvPairingReceiver _receiver;
  PairingLink? _link;

  @override
  void initState() {
    super.initState();
    final auth = Provider.of<AuthProvider>(context, listen: false);
    _receiver = TvPairingReceiver(
        signIn: (login) => signInWithPairedLogin(auth, login));
    _receiver.start().then((link) {
      if (mounted) setState(() => _link = link);
    }, onError: (Object e) {
      debugPrint('[TvPairing] not listening: $e');
    });
  }

  @override
  void dispose() {
    _receiver.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final link = _link;
    if (link == null) return const SizedBox.shrink();
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
          ),
          child: QrImageView(data: link.uri.toString(), size: 220),
        ),
        const SizedBox(height: 12),
        Text(
          AppLocalizations.of(context)!.tvPairingScan,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyLarge,
        ),
      ],
    );
  }
}
