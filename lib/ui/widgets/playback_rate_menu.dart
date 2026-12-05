import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart';
import 'package:prism_ui/prism_ui.dart';

import '../../state/callbook_controller.dart';

class PlaybackRateMenu extends StatelessWidget {
  const PlaybackRateMenu({super.key, required this.controller});

  final CallbookController controller;

  static const _rates = [0.5, 0.75, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0];

  static String _label(double rate) =>
      '${rate == rate.truncateToDouble() ? rate.toInt() : rate}×';

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    return ListenableBuilder(
      listenable: controller.alignmentListenable,
      builder: (context, _) {
        final rate = controller.playbackRate;
        return PopupAnchor(
          placement: PopupPlacement.overAnchorStart,
          targetBuilder: (open) => Semantics(
            button: true,
            label: '播放倍速',
            value: _label(rate),
            child: PressSurface(
              fill: scheme.surfaceContainerHigh,
              shape: AppShape.full,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              onPressed: open,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    rate == 1 ? '倍速' : _label(rate),
                    style: AppTextStyle.caption1
                        .of(context, emphasized: true)
                        .copyWith(color: scheme.onSurface),
                  ),
                  const SizedBox(width: 3),
                  GlyphIcon(
                    Glyphs.chevronDown,
                    size: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          popupBuilder: (_) => PopupMenu(
            maxVisibleItems: _rates.length,
            items: [
              for (final option in _rates.reversed)
                PopupMenuItem(
                  label: _label(option),
                  checked: option == controller.playbackRate,
                  onPressed: () => controller.setPlaybackRate(option),
                ),
            ],
          ),
        );
      },
    );
  }
}
