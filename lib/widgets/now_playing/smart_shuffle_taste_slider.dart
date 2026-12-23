import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../providers/player_provider.dart';

/// Smart Shuffle's slider, from the songs heard least to those liked most. Letting go re-picks the songs
/// after the current one. Held at its right end for [unhingeAfter], it gives way to Exclusive Liked mode
/// (PlayerProvider.exclusiveLiked), shown as a badge that a tap turns back into the slider.
class SmartShuffleTasteSlider extends StatefulWidget {
  const SmartShuffleTasteSlider(
      {super.key, required this.color, this.compact = false});

  /// The colour of the end labels, to sit with the text around it.
  final Color color;

  /// One short row, for the desktop player bar.
  final bool compact;

  static const unhingeAfter = Duration(seconds: 3);

  @override
  State<SmartShuffleTasteSlider> createState() =>
      _SmartShuffleTasteSliderState();
}

class _SmartShuffleTasteSliderState extends State<SmartShuffleTasteSlider> {
  /// The position while dragging; null shows the player's.
  double? _dragging;

  /// Runs while the slider is held at its right end.
  Timer? _unhinge;

  void _hold(double v) {
    setState(() => _dragging = v);
    if (v < 1) {
      _unhinge?.cancel();
      _unhinge = null;
    } else {
      _unhinge ??= Timer(SmartShuffleTasteSlider.unhingeAfter, () {
        _unhinge = null;
        setState(() => _dragging = null);
        HapticFeedback.heavyImpact();
        context.read<PlayerProvider>().setExclusiveLiked(true);
      });
    }
  }

  @override
  void dispose() {
    _unhinge?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final player = context.watch<PlayerProvider>();
    final label =
        TextStyle(fontSize: widget.compact ? 10 : 11, color: widget.color);
    Widget end(String text) => Flexible(
        child: Text(text,
            style: label, maxLines: 1, overflow: TextOverflow.ellipsis));
    final row = Row(
      key: const ValueKey('smart-shuffle-taste'),
      children: [
        if (player.smartMix == SmartMix.kids)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Tooltip(
              message: l10n.smartMixKids,
              child: Icon(Icons.child_care_rounded,
                  key: const ValueKey('smart-mix-kids-marker'),
                  size: widget.compact ? 12 : 14,
                  color: widget.color),
            ),
          ),
        if (player.exclusiveLiked)
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Tooltip(
                message: l10n.exclusiveLikedLeave,
                child: InkWell(
                  key: const ValueKey('exclusive-liked-badge'),
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => player.setExclusiveLiked(false),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.favorite_rounded,
                          size: widget.compact ? 11 : 13,
                          color: Theme.of(context).colorScheme.primary),
                      const SizedBox(width: 4),
                      Flexible(
                          child: Text(l10n.exclusiveLiked,
                              style: label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis)),
                    ]),
                  ),
                ),
              ),
            ),
          )
        else ...[
          end(l10n.smartShuffleTasteNew),
          Expanded(
            flex: 2,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              ),
              child: Slider(
                value: _dragging ?? player.smartShuffleTaste,
                semanticFormatterCallback: (_) => l10n.smartShuffleTasteLabel,
                onChanged: _hold,
                onChangeEnd: (v) {
                  _unhinge?.cancel();
                  _unhinge = null;
                  setState(() => _dragging = null);
                  player.setSmartShuffleTaste(v);
                },
              ),
            ),
          ),
          end(l10n.smartShuffleTasteFavourites),
        ],
      ],
    );
    return widget.compact ? SizedBox(height: 20, child: row) : row;
  }
}
