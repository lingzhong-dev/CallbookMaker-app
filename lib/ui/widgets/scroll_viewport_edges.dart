import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart';

import '../theme/app_tokens.dart';

/// Softens the exposed ends of an independently scrolling desktop pane.
class ScrollViewportEdges extends StatefulWidget {
  const ScrollViewportEdges({super.key, required this.child});

  final Widget child;

  @override
  State<ScrollViewportEdges> createState() => _ScrollViewportEdgesState();
}

class _ScrollViewportEdgesState extends State<ScrollViewportEdges> {
  bool _top = false;
  bool _bottom = false;

  void _sync(ScrollMetrics metrics, int depth) {
    if (depth != 0 || metrics.axis != Axis.vertical) return;
    final top = metrics.extentBefore > 0.5;
    final bottom = metrics.extentAfter > 0.5;
    if (_top == top && _bottom == bottom) return;
    setState(() {
      _top = top;
      _bottom = bottom;
    });
  }

  @override
  Widget build(BuildContext context) {
    final surface = context.colorScheme.surface;
    Widget edge(bool top) => Positioned(
      left: 0,
      right: 0,
      top: top ? 0 : null,
      bottom: top ? null : 0,
      height: 12,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: [surface, surface.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
    );
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) {
        _sync(n.metrics, n.depth);
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          _sync(n.metrics, n.depth);
          return false;
        },
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(AppTokens.radiusCard),
          child: Stack(
            fit: StackFit.passthrough,
            children: [
              widget.child,
              if (_top) edge(true),
              if (_bottom) edge(false),
            ],
          ),
        ),
      ),
    );
  }
}
