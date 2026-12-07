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

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/artwork_colors.dart';
import 'package:musify/services/settings_manager.dart';

/// Glow strength at the centre, by theme.
double artworkGlowStrength(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark ? 0.3 : 0.22;

// (1 - x²)³ from the centre (x = 0) to the edge (x = 1): no visible rim.
const _falloffStops = [0.0, 0.25, 0.5, 0.75, 1.0];
const _falloff = [1.0, 0.82, 0.42, 0.084, 0.0];

/// Paints one soft glow in an oval, sharing the same falloff for every light.
class _SoftGlow {
  final _paint = Paint();
  Color? _color;
  double? _alpha;

  void paint(Canvas canvas, Rect bounds, Color color, double alpha) {
    if (bounds.isEmpty || alpha <= 0) return;
    // Cache the unit gradient so moving a light only changes its transform.
    if (_color != color || _alpha != alpha) {
      _color = color;
      _alpha = alpha;
      _paint.shader = RadialGradient(
        colors: [for (final f in _falloff) color.withValues(alpha: alpha * f)],
        stops: _falloffStops,
      ).createShader(const Rect.fromLTWH(-1, -1, 2, 2));
    }
    canvas
      ..save()
      ..translate(bounds.center.dx, bounds.center.dy)
      ..scale(bounds.width / 2, bounds.height / 2)
      ..drawCircle(Offset.zero, 1, _paint)
      ..restore();
  }
}

/// Remembers the first artwork's palette across mounts of a single page.
class GlowColorMemory {
  Color? _artworkColor;
}

/// The glow colours of a set of artworks, by index. They ease from one set
/// to the next, and each fades in when its artwork's colour arrives.
///
/// The first colours also open [reveal]: the glow expanding into the page,
/// once per session for a cached page. Reopening that page starts settled;
/// changing a song or theme only transitions its colours.
class GlowColors {
  GlowColors(TickerProvider vsync, {this.cacheKey, this.colorMemory})
    : _transition = AnimationController(
        vsync: vsync,
        duration: const Duration(milliseconds: 1200),
        value: 1,
      ),
      _reveal = AnimationController(
        vsync: vsync,
        duration: const Duration(milliseconds: 1400),
      ) {
    _transition.addStatusListener((status) {
      if (status == AnimationStatus.completed) _from = {};
    });
  }

  static final _revealed = <String>{};
  final String? cacheKey;
  final GlowColorMemory? colorMemory;
  late final bool _wasRevealed =
      cacheKey != null && _revealed.contains(cacheKey);
  bool _reduceMotion = false;

  set reduceMotion(bool value) {
    if (_reduceMotion == value) return;
    _reduceMotion = value;
    if (value) {
      if (!_transition.isCompleted) _transition.value = 1;
      _maybeReveal();
    }
  }

  final AnimationController _transition;
  final AnimationController _reveal;
  late final Listenable listenable = Listenable.merge([_transition, _reveal]);
  var _from = <int, Color>{};
  var _to = <int, Color>{};
  List<String?>? _sources;
  Color? _appColor;
  bool? _allowNetwork;
  int _generation = 0;
  Timer? _flush;

  /// 0 to 1 while the glow first expands; painters fade it in with this.
  double get reveal => Curves.easeOutCubic.transform(_reveal.value);

  /// The glow's size against its full size while it expands.
  double get grow => 0.4 + 0.6 * reveal;

  /// The colour of glow [index] now; its alpha carries the fade.
  Color? colorAt(int index) {
    if (_transition.isCompleted) return _to[index];
    final from = _from[index];
    final to = _to[index];
    if (from == null && to == null) return null;
    return Color.lerp(
      from ?? to!.withAlpha(0),
      to ?? from!.withAlpha(0),
      Curves.easeInOut.transform(_transition.value),
    );
  }

  /// Glows for [sources]; one without artwork, or without a colour found in
  /// it, glows in [appColor]. Revisited pages reuse their settled reveal.
  void update(
    List<String?> sources,
    Color appColor, {
    bool allowNetwork = true,
  }) {
    if (appColor == _appColor &&
        allowNetwork == _allowNetwork &&
        listEquals(sources, _sources)) {
      return;
    }
    final reopening = _appColor == null && _wasRevealed;
    _sources = List.of(sources);
    _appColor = appColor;
    _allowNetwork = allowNetwork;
    final generation = ++_generation;
    _flush?.cancel();
    _flush = null;

    final next = <int, Color>{};
    final pending = <Future<(int, Color?)>>[];
    for (var i = 0; i < sources.length; i++) {
      final source = sources[i];
      final memory = i == 0 ? colorMemory : null;
      if (source == null || source.isEmpty) {
        memory?._artworkColor = null;
        next[i] = appColor;
      } else if (ArtworkColors.isCached(source)) {
        final color = ArtworkColors.cached(source);
        memory?._artworkColor = color;
        next[i] = color ?? appColor;
      } else if (!allowNetwork && source.startsWith('http')) {
        memory?._artworkColor = null;
        next[i] = appColor;
      } else {
        // Until its colour is read, a glow keeps the one it has, so a new
        // song doesn't dip to dark first.
        final current =
            _to[i] ?? memory?._artworkColor ?? (reopening ? appColor : null);
        if (current != null) next[i] = current;
        pending.add(ArtworkColors.of(source).then((color) => (i, color)));
      }
    }
    _retarget(next, animate: !reopening);

    // Colours still to read arrive in batches, at most one transition per
    // 150 ms, so neither a slow artwork nor many quick ones hold the rest.
    final arrived = <int, Color?>{};
    for (final read in pending) {
      read.then((found) {
        if (generation != _generation) return;
        if (found.$2 == null && !ArtworkColors.isCached(sources[found.$1]!)) {
          _sources = null;
        }
        arrived[found.$1] = found.$2;
        _flush ??= Timer(const Duration(milliseconds: 150), () {
          _flush = null;
          if (generation != _generation || arrived.isEmpty) return;
          if (arrived.containsKey(0)) colorMemory?._artworkColor = arrived[0];
          _retarget({
            ..._to,
            for (final entry in arrived.entries)
              entry.key: entry.value ?? appColor,
          }, animate: !reopening || colorMemory != null);
          arrived.clear();
        });
      });
    }
  }

  bool _held = false;

  /// Keeps the glow from expanding, e.g. while its page slides in; it
  /// expands once released.
  set held(bool value) {
    if (_held == value) return;
    _held = value;
    _maybeReveal();
  }

  void _maybeReveal() {
    if (_reveal.isCompleted) return;
    if (_wasRevealed || _reduceMotion) {
      _reveal.value = 1;
      return;
    }
    if (!_held && _to.isNotEmpty && !_reveal.isAnimating) {
      if (cacheKey case final key?) {
        // Bound session memory while retaining common cached pages.
        if (_revealed.length >= 256) _revealed.remove(_revealed.first);
        _revealed.add(key);
      }
      _reveal.forward();
    }
  }

  void _retarget(Map<int, Color> next, {required bool animate}) {
    if (mapEquals(next, _to)) {
      if (!_transition.isCompleted && !_transition.isAnimating) {
        _transition.forward();
      }
      _maybeReveal();
      return;
    }
    _from = {
      for (final i in {..._from.keys, ..._to.keys})
        if (colorAt(i) case final color? when color.a > 0) i: color,
    };
    _to = next;
    if (_reduceMotion || !animate || (_held && _reveal.isDismissed)) {
      _from = {};
      _transition.value = 1;
    } else {
      _transition.forward(from: 0);
    }
    _maybeReveal();
  }

  /// Stops frames and discards pending colours while the effect is off.
  void suspend() {
    _generation++;
    _flush?.cancel();
    _flush = null;
    _sources = null;
    _transition.stop();
    _reveal.stop();
  }

  void dispose() {
    suspend();
    _transition.dispose();
    _reveal.dispose();
  }
}

/// The page background for an artwork (or the app colour, without one),
/// when the dynamic background is on: a large light of its colour from the
/// top, centred on the content (pages put their artwork there), emptying into
/// the page, and a fainter neighbouring hue low on one side. Both are circles
/// sized by the page, so they keep their shape on a tall phone as on a wide
/// window, and they reach under the desktop rail, which floats over them.
class PageGlow extends StatefulWidget {
  const PageGlow({
    super.key,
    required this.source,
    this.waiting = false,
    this.cacheKey,
    this.allowEnhanced = false,
    this.colorMemory,
  });

  final String? cacheKey;
  final GlowColorMemory? colorMemory;

  /// The artwork's network URL or file path.
  final String? source;

  /// Holds the glow back until false, so it expands once its page is in view.
  final bool waiting;

  /// Lets the player use the richer, slowly moving gradient.
  final bool allowEnhanced;

  @override
  State<PageGlow> createState() => _PageGlowState();
}

class _PageGlowState extends State<PageGlow> with TickerProviderStateMixin {
  GlowColors? _colors;
  _GlowDrift? _drift;
  late Color _themePrimary;
  bool _reduceMotion = false;

  bool get _enhancedActive =>
      widget.allowEnhanced &&
      dynamicBackground.value &&
      dynamicBackgroundV2.value;

  void _updateGlow() {
    if (!dynamicBackground.value) {
      _colors?.suspend();
      return;
    }
    (_colors ??= GlowColors(
        this,
        cacheKey: widget.cacheKey ?? 'page:${widget.source ?? 'theme'}',
        colorMemory: widget.colorMemory,
      ))
      ..reduceMotion = _reduceMotion
      ..held = widget.waiting
      ..update(
        [widget.source],
        _themePrimary,
        allowNetwork: !offlineMode.value,
      );
  }

  void _syncDrift() {
    final shouldAnimate =
        _enhancedActive && !widget.waiting && !_reduceMotion && _tickerEnabled;
    if (shouldAnimate) {
      (_drift ??= _GlowDrift()).start();
    } else {
      _drift?.stop();
    }
  }

  bool _tickerEnabled = true;

  /// The settings the glow follows, as one listenable: the dynamic
  /// background, the network (the artwork may need it) and, in the player,
  /// the enhanced mode.
  Listenable _settingsFor(bool enhanced) => Listenable.merge([
    dynamicBackground,
    offlineMode,
    if (enhanced) dynamicBackgroundV2,
  ]);

  late Listenable _settings = _settingsFor(widget.allowEnhanced);

  void _onSettingsChanged() => setState(() {
    _updateGlow();
    _syncDrift();
  });

  @override
  void initState() {
    super.initState();
    _settings.addListener(_onSettingsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _themePrimary = Theme.of(context).colorScheme.primary;
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    _updateGlow();
    _syncDrift();
  }

  @override
  void didUpdateWidget(PageGlow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.allowEnhanced != widget.allowEnhanced) {
      _settings.removeListener(_onSettingsChanged);
      _settings = _settingsFor(widget.allowEnhanced)
        ..addListener(_onSettingsChanged);
    }
    _updateGlow();
    _syncDrift();
  }

  @override
  void dispose() {
    _settings.removeListener(_onSettingsChanged);
    _colors?.dispose();
    _drift?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = _colors;
    if (!dynamicBackground.value || colors == null) {
      return const SizedBox.expand();
    }
    final vivid = _enhancedActive;
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _PageGlowPainter(
          colors: colors,
          strength: artworkGlowStrength(context),
          contentLeft: MediaQuery.paddingOf(context).left,
          vivid: vivid,
          drift: vivid ? _drift : null,
          dark: Theme.of(context).brightness == Brightness.dark,
        ),
      ),
    );
  }
}

/// The slow loop of the enhanced glow, 0 to 1 every [_period]. A timer, not a
/// ticker, moves it at 20 frames a second: a ticker asks for a frame on every
/// refresh, and the lights are huge and soft, so each frame is a costly
/// full-screen fill. It pauses with the app.
class _GlowDrift extends ChangeNotifier
    with WidgetsBindingObserver
    implements ValueListenable<double> {
  static const _period = Duration(seconds: 20);
  static const _frame = Duration(milliseconds: 50);

  Timer? _timer;
  bool _wanted = false;
  final _clock = Stopwatch();
  double _value = 0;

  @override
  double get value => _value;

  void start() {
    if (_wanted) return;
    _wanted = true;
    WidgetsBinding.instance.addObserver(this);
    _run();
  }

  void stop() {
    if (!_wanted) return;
    _wanted = false;
    WidgetsBinding.instance.removeObserver(this);
    _halt();
  }

  void _run() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (_timer != null ||
        (state != null && state != AppLifecycleState.resumed)) {
      return;
    }
    _clock
      ..reset()
      ..start();
    _timer = Timer.periodic(_frame, (_) {
      _value =
          (_value + _clock.elapsedMicroseconds / _period.inMicroseconds) % 1;
      _clock.reset();
      notifyListeners();
    });
  }

  void _halt() {
    _timer?.cancel();
    _timer = null;
    _clock.stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_wanted) return;
    if (state == AppLifecycleState.resumed) {
      _run();
    } else {
      _halt();
    }
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}

class _PageGlowPainter extends CustomPainter {
  _PageGlowPainter({
    required this.colors,
    required this.strength,
    required this.contentLeft,
    this.vivid = false,
    this.drift,
    this.dark = true,
  }) : super(
         repaint: drift == null
             ? colors.listenable
             : Listenable.merge([colors.listenable, drift]),
       );

  final GlowColors colors;
  final double strength;

  /// Where the content starts, past the desktop rail.
  final double contentLeft;
  final bool vivid;
  final ValueListenable<double>? drift;
  final bool dark;
  final _first = _SoftGlow();
  final _second = _SoftGlow();
  final _third = _SoftGlow();
  Color? _sourceColor;
  late Color _primaryColor;
  late Color _warmColor;
  late Color _coolColor;

  void _updatePalette(Color color) {
    if (color == _sourceColor) return;
    _sourceColor = color;
    final hsl = HSLColor.fromColor(color);
    // Neutral artwork and grays mid-transition keep their original hue.
    final sat = (hsl.saturation * 1.12).clamp(0.0, 0.88);
    final neutral = hsl.saturation < 0.08;
    _primaryColor = hsl.withSaturation(sat).toColor();
    _warmColor = neutral
        ? _primaryColor
        : hsl.withHue((hsl.hue + 28) % 360).withSaturation(sat).toColor();
    _coolColor = neutral
        ? _primaryColor
        : hsl
              .withHue((hsl.hue + 332) % 360)
              .withSaturation((sat * 0.9).clamp(0.0, 0.84))
              .toColor();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final color = colors.colorAt(0);
    if (color == null || color.a == 0) return;
    final reveal = colors.reveal;
    final alpha = strength * color.a * reveal;
    if (alpha <= 0) return;
    final reach = size.shortestSide + size.longestSide * 0.35;
    final grow = colors.grow;

    // The lights are larger than the page and a painter does not clip: while
    // the player slides over the shell, they would shine beyond its edges.
    canvas.clipRect(Offset.zero & size);

    if (vivid) {
      _updatePalette(color);
      final phase = (drift?.value ?? 0.0) * math.pi * 2;
      final boost = dark ? 1.55 : 1.3;
      final vividAlpha = (alpha * boost).clamp(0.0, dark ? 0.58 : 0.42);

      // Three slowly drifting radial lights for a richer, living backdrop.
      final cx = (contentLeft + size.width) / 2;
      _first.paint(
        canvas,
        Rect.fromCircle(
          center: Offset(
            cx + math.sin(phase) * size.width * 0.16,
            size.height * 0.14 + math.cos(phase) * size.height * 0.08,
          ),
          radius: reach * 0.92 * grow,
        ),
        _primaryColor,
        vividAlpha,
      );
      _second.paint(
        canvas,
        Rect.fromCircle(
          center: Offset(
            size.width * 0.82 + math.cos(phase + 1.2) * size.width * 0.14,
            size.height * 0.72 + math.sin(phase + 1.2) * size.height * 0.12,
          ),
          radius: reach * 0.68 * grow,
        ),
        _warmColor,
        vividAlpha * 0.72,
      );
      _third.paint(
        canvas,
        Rect.fromCircle(
          center: Offset(
            contentLeft +
                size.width * 0.18 +
                math.sin(phase + 2.6) * size.width * 0.12,
            size.height * 0.58 + math.cos(phase + 2.6) * size.height * 0.14,
          ),
          radius: reach * 0.58 * grow,
        ),
        _coolColor,
        vividAlpha * 0.58,
      );
      return;
    }

    // Classic two-light stage glow.
    final hsl = HSLColor.fromColor(color);
    _first.paint(
      canvas,
      Rect.fromCircle(
        center: Offset(size.width * 0.85, size.height * 0.82),
        radius: reach * 0.48 * grow,
      ),
      hsl.withHue((hsl.hue + 28) % 360).toColor(),
      alpha * 0.5,
    );
    _second.paint(
      canvas,
      Rect.fromCircle(
        center: Offset((contentLeft + size.width) / 2, 0),
        radius: reach * 0.85 * grow,
      ),
      color,
      alpha,
    );
  }

  @override
  bool shouldRepaint(_PageGlowPainter oldDelegate) =>
      oldDelegate.strength != strength ||
      oldDelegate.colors != colors ||
      oldDelegate.contentLeft != contentLeft ||
      oldDelegate.vivid != vivid ||
      oldDelegate.drift != drift ||
      oldDelegate.dark != dark;
}
