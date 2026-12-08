import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../providers/player_provider.dart';

/// The shuffle button's long-press menu: Smart Shuffle over the whole library, or the kids' mix.
Future<void> showSmartMixMenu(BuildContext context) async {
  final player = context.read<PlayerProvider>();
  final l10n = AppLocalizations.of(context)!;
  final mix = await showModalBottomSheet<SmartMix>(
    context: context,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            key: const ValueKey('smart-mix-all'),
            leading: const Icon(Icons.auto_awesome_rounded),
            title: Text(l10n.smartShuffle),
            onTap: () => Navigator.pop(sheet, SmartMix.all),
          ),
          ListTile(
            key: const ValueKey('smart-mix-kids'),
            leading: const Icon(Icons.child_care_rounded),
            title: Text(l10n.smartMixKids),
            subtitle: player.kidsMixAvailable
                ? null
                : Text(l10n.smartMixKidsUnavailable),
            enabled: player.kidsMixAvailable,
            onTap: () => Navigator.pop(sheet, SmartMix.kids),
          ),
        ],
      ),
    ),
  );
  if (mix == null) return;
  if (player.shuffleEnabled) player.toggleShuffle(forceValue: false);
  await player.smartShuffle(mix: mix);
}
