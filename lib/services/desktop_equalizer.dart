/// Platform-agnostic equalizer band metadata for Android and Desktop.
class EqualizerBandInfo {
  const EqualizerBandInfo({required this.centerFrequency, required this.gain});

  final double centerFrequency;
  final double gain;
}

/// Platform-agnostic equalizer parameters for Android and Desktop.
class EqualizerParametersInfo {
  const EqualizerParametersInfo({
    required this.minDecibels,
    required this.maxDecibels,
    required this.bands,
  });

  final double minDecibels;
  final double maxDecibels;
  final List<EqualizerBandInfo> bands;
}

/// Standard 10-band desktop equalizer frequencies (Hz).
const desktopEqualizerFrequencies = <double>[
  32,
  64,
  125,
  250,
  500,
  1000,
  2000,
  4000,
  8000,
  16000,
];

const desktopEqualizerMinDb = -12.0;
const desktopEqualizerMaxDb = 12.0;

/// Named mpv audio filter label used for the desktop equalizer.
const desktopEqualizerFilterLabel = 'zenify_eq';

/// Builds an mpv `lavfi` parametric equalizer filter string for [gains], or
/// returns `null` when [enabled] is false or every band is effectively flat
/// (`|gain| < 0.05` dB) so no DSP runs while the equalizer is unused.
String? buildDesktopEqualizerFilter({
  required bool enabled,
  required List<double> gains,
}) {
  if (!enabled) return null;
  final parts = <String>[];
  final count = gains.length < desktopEqualizerFrequencies.length
      ? gains.length
      : desktopEqualizerFrequencies.length;
  for (var i = 0; i < count; i++) {
    final gain = gains[i].clamp(desktopEqualizerMinDb, desktopEqualizerMaxDb);
    if (gain.abs() < 0.05) continue;
    final freq = desktopEqualizerFrequencies[i].round();
    parts.add(
      'equalizer=f=$freq:width_type=o:w=1:g=${gain.toStringAsFixed(1)}',
    );
  }
  if (parts.isEmpty) return null;
  return 'lavfi=[${parts.join(',')}]';
}
