/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Shows [frontWidget] or, when [flipped], [backWidget], turning round like
/// a card between them (the player's artwork flip from the original Musify).
class FlipCard extends StatefulWidget {
  const FlipCard({
    super.key,
    required this.frontWidget,
    required this.backWidget,
    required this.flipped,
  });

  final Widget frontWidget;
  final Widget backWidget;
  final bool flipped;

  @override
  State<FlipCard> createState() => _FlipCardState();
}

class _FlipCardState extends State<FlipCard>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    // Slower than the rest of the app on purpose: the flip is a show.
    duration: const Duration(milliseconds: 640),
    vsync: this,
    value: widget.flipped ? 1 : 0,
  );
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_reduceMotion && _controller.isAnimating) {
      _controller.value = widget.flipped ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(FlipCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.flipped == oldWidget.flipped) return;
    if (_reduceMotion) {
      _controller.value = widget.flipped ? 1 : 0;
    } else {
      widget.flipped ? _controller.forward() : _controller.reverse();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final angle = _controller.value * math.pi;
        // Compensate for 3D perspective expansion at the 90° midpoint so large
        // desktop covers never protrude over the song title below them.
        final scale = 1.0 - 0.14 * math.sin(angle);
        // Only the side in view is built.
        return Transform(
          alignment: Alignment.center,
          transform: Matrix4.identity()
            ..setEntry(3, 2, 0.0007)
            ..scaleByDouble(scale, scale, 1, 1)
            ..rotateY(-angle),
          child: angle <= math.pi / 2
              ? widget.frontWidget
              : Transform(
                  alignment: Alignment.center,
                  transform: Matrix4.rotationY(math.pi),
                  child: widget.backWidget,
                ),
        );
      },
    );
  }
}
