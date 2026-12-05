import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/artwork_colors.dart';

List<int> _pixels(List<Color> colors) => [
  for (final c in colors) ...[
    (c.r * 255).round(),
    (c.g * 255).round(),
    (c.b * 255).round(),
    255,
  ],
];

void main() {
  test('prefers the vivid part of an artwork over its dull background', () {
    final pixels = _pixels([
      for (var i = 0; i < 80; i++) const Color(0xFF202020),
      for (var i = 0; i < 20; i++) const Color(0xFFE53935),
    ]);

    final color = ArtworkColors.vividColor(pixels)!;
    final hsv = HSVColor.fromColor(color);

    expect(
      hsv.hue,
      closeTo(HSVColor.fromColor(const Color(0xFFE53935)).hue, 4),
    );
    expect(hsv.saturation, greaterThanOrEqualTo(0.45));
    expect(hsv.value, greaterThanOrEqualTo(0.6));
  });

  test('grey artwork glows grey, not in the app colour', () {
    final pixels = _pixels([
      for (var i = 0; i < 50; i++) const Color(0xFF808080),
      for (var i = 0; i < 50; i++) const Color(0xFF101010),
    ]);

    final color = ArtworkColors.vividColor(pixels)!;
    final hsv = HSVColor.fromColor(color);
    expect(hsv.saturation, 0);
    expect(hsv.value, inInclusiveRange(0.5, 0.85));

    final black = _pixels([
      for (var i = 0; i < 100; i++) const Color(0xFF050505),
    ]);
    expect(
      HSVColor.fromColor(ArtworkColors.vividColor(black)!).value,
      closeTo(0.5, 0.01),
    );
  });

  test('transparent pixels are ignored', () {
    expect(ArtworkColors.vividColor([255, 0, 0, 0]), isNull);
  });

  test('opposite colours glow in the stronger one, not grey', () {
    final pixels = _pixels([
      for (var i = 0; i < 60; i++) const Color(0xFFE53935),
      for (var i = 0; i < 40; i++) const Color(0xFF39E5E1),
    ]);
    final hsv = HSVColor.fromColor(ArtworkColors.vividColor(pixels)!);
    expect(
      hsv.hue,
      closeTo(HSVColor.fromColor(const Color(0xFFE53935)).hue, 4),
    );
    expect(hsv.saturation, greaterThanOrEqualTo(0.45));
  });

  test('a faint tint still glows in its colour', () {
    final pixels = _pixels([
      for (var i = 0; i < 100; i++) const Color(0xFF8A7B6A),
    ]);
    expect(
      HSVColor.fromColor(ArtworkColors.vividColor(pixels)!).saturation,
      greaterThanOrEqualTo(0.45),
    );
  });
}
