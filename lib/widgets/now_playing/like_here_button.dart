import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../providers/player_provider.dart';
import '../../services/like_here.dart';

/// "Like here": next to the heart while a context is on (a workout, home), it likes the song in that context as
/// well as starring it. Absent while no context is on, while the queue plays from an isolated playlist (whose
/// songs count only within it), or where the app runs without [LikeHere].
class LikeHereButton extends StatelessWidget {
  const LikeHereButton({super.key, this.size = 24});

  final double size;

  static IconData iconFor(List<String> contexts) => switch (contexts.first) {
        'workout' => Icons.fitness_center_rounded,
        'home' => Icons.home_rounded,
        'car' => Icons.directions_car_rounded,
        _ => Icons.place_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final LikeHere likeHere;
    try {
      likeHere = Provider.of<LikeHere>(context);
    } on ProviderNotFoundException {
      return const SizedBox.shrink();
    }
    if (likeHere.active.isEmpty) return const SizedBox.shrink();
    PlayerProvider? player;
    try {
      player = Provider.of<PlayerProvider>(context);
    } on ProviderNotFoundException {
      player = null;
    }
    if (player?.isolatedPlaylist != null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final where = likeHere.active.join(', ');
    final liked = likeHere.likedHere;
    return IconButton(
      key: const ValueKey('like-here'),
      tooltip: liked ? l10n.likedHere(where) : l10n.likeHere(where),
      icon: Icon(
        iconFor(likeHere.active),
        size: size,
        color: liked ? Theme.of(context).colorScheme.primary : Colors.white54,
      ),
      onPressed: () async {
        try {
          await likeHere.toggle();
        } catch (_) {
          if (context.mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(l10n.likeHereFailed)));
          }
        }
      },
    );
  }
}
