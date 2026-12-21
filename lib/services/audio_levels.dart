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
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:rxdart/rxdart.dart';

/// What is playing right now, each from 0 to 1: how loud, how much a beat
/// just hit (onset), and the level of each of [AudioLevels.bandCount]
/// frequency bands, from sub-bass to treble.
typedef AudioLevel = ({double loud, double onset, List<double> bands});

/// A raw reading: the overall amplitude and each band's, linear.
typedef _Frame = ({double loud, List<double> bands});

/// Live levels of the audio Zenify plays, for the player's waves.
///
/// Only with [WaveReading.precise]; the simple reading is the waves' own
/// motion. Desktop reads them from filters in libmpv, which plays the audio
/// anyway. Android reads them from its Visualizer, which needs the audio
/// recording permission, asked for when the user chooses the precise reading.
/// Either way the reader runs only while something listens, the app is in
/// view and something plays.
class AudioLevels {
  AudioLevels._();

  static const bandCount = 5;

  static const _methods = MethodChannel('zenify/audio_levels');
  static const _frames = MethodChannel('zenify/audio_levels/frames');

  /// mpv's label for the filters; their numbers land in `af-metadata/zviz`.
  /// They are in the chain only while a visible reader is polling.
  static const _label = 'zviz';
  static const _mono = 'pan=mono|c0=0.5*c0+0.5*c1';

  /// Five mono copies of the sound through a low-pass, three band-passes and
  /// a high-pass become extra channels for astats to measure; the last pan
  /// drops them again, so what plays is unchanged. Simple filters, cheaper
  /// than an FFT.
  static const _bandsFilter =
      'lavfi=[aformat=channel_layouts=stereo,'
      'asplit=6[o][a][b][c][d][e];'
      '[a]$_mono,lowpass=f=90[A];'
      '[b]$_mono,bandpass=f=180:width_type=o:w=1.2[B];'
      '[c]$_mono,bandpass=f=600:width_type=o:w=1.5[C];'
      '[d]$_mono,bandpass=f=2000:width_type=o:w=1.5[D];'
      '[e]$_mono,highpass=f=6000[E];'
      '[o][A][B][C][D][E]amerge=inputs=6,'
      'astats=metadata=1:reset=1:measure_overall=none:'
      'measure_perchannel=RMS_level,'
      'pan=stereo|c0=c0|c1=c1]';

  /// Use native speed control so changing speed preserves the filter chain.
  static void configureDesktop() {
    JustAudioMediaKit.pitch = false;
  }

  /// Whether levels can be read now: the precise reading is chosen and, on
  /// Android, its permission still granted.
  static Future<bool> get available async {
    if (waveReading.value != WaveReading.precise) return false;
    if (isDesktopPlatform) return MediaKitPlayer.latest != null;
    if (!isAndroidPlatform) return false;
    try {
      return await _methods.invokeMethod<bool>('hasPermission') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Asks for the audio recording permission the precise reading needs on
  /// Android; true once granted, and right away elsewhere.
  static Future<bool> requestAccess() async {
    if (!isAndroidPlatform) return true;
    try {
      return await _methods.invokeMethod<bool>('requestPermission') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static StreamController<AudioLevel>? _levels;
  static var _normalizer = _Normalizer();
  static String? _normalizedTrack;

  /// Forgets the shared reader and the song's peaks, so each test starts clean.
  @visibleForTesting
  static void resetForTesting() {
    unawaited(_levels?.close());
    _levels = null;
    _normalizer = _Normalizer();
    _normalizedTrack = null;
  }

  /// Levels while listened to and [available]. Every listener shares one
  /// reader, which stops with the last one and while the app is out of view.
  static Stream<AudioLevel> listen() {
    if (_levels case final existing?) return existing.stream;

    late final StreamController<AudioLevel> shared;
    StreamSubscription<_Frame>? source;
    AppLifecycleListener? lifecycle;

    var listening = false;
    var visible = true;
    var transition = Future<void>.value();

    // Flutter draws nothing out of view, but the native reader would go on.
    bool inView(AppLifecycleState? state) =>
        state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached;

    bool wanted() =>
        listening &&
        visible &&
        showPlayerVisualizer.value &&
        waveReading.value == WaveReading.precise;

    // EventChannel cancellation is asynchronous. Finish releasing the old
    // reader before attaching another, including after a surface remount.
    void update() {
      // A failed release must not break the chain: later changes still run.
      transition = transition
          .then((_) async {
            // A desktop reader can wait for a replacement player without
            // going away. Android needs permission before attaching.
            if (wanted() &&
                (isDesktopPlatform || await available) &&
                wanted()) {
              source ??= (isDesktopPlatform ? _mpvFrames() : _androidFrames())
                  .listen((frame) {
                    // The song's peaks outlive a pause: starting them afresh
                    // at the resume reads the first sound as the loudest.
                    final current = audioHandler.mediaItem.valueOrNull?.id;
                    if (current != _normalizedTrack) {
                      _normalizedTrack = current;
                      _normalizer = _Normalizer();
                    }
                    if (!shared.isClosed) shared.add(_normalizer(frame));
                  });
            } else {
              try {
                await source?.cancel();
              } finally {
                source = null;
              }
            }
          })
          .catchError((Object _) {});
    }

    shared = StreamController.broadcast(
      onListen: () {
        listening = true;
        showPlayerVisualizer.addListener(update);
        waveReading.addListener(update);
        visible = inView(WidgetsBinding.instance.lifecycleState);
        lifecycle = AppLifecycleListener(
          onStateChange: (state) {
            visible = inView(state);
            update();
          },
        );
        update();
      },
      onCancel: () {
        showPlayerVisualizer.removeListener(update);
        waveReading.removeListener(update);
        lifecycle?.dispose();
        lifecycle = null;
        listening = false;
        update();
      },
    );
    _levels = shared;
    return shared.stream;
  }

  /// Readings from Android's Visualizer: the overall level, then each band.
  /// Follows the player's audio session: none before the first playback
  /// (session 0, the whole output, needs another permission) and a new one
  /// when the player recreates it.
  static Stream<_Frame> _androidFrames() {
    return audioHandler.audioPlayer.androidAudioSessionIdStream
        .whereType<int>()
        .distinct()
        .where((session) => session > 0)
        .switchMap(_recoveringSessionFrames)
        .map((event) {
          final values = (event as List).cast<num>();
          return (
            loud: values[0].toDouble(),
            bands: [for (final v in values.skip(1)) v.toDouble()],
          );
        })
        // Malformed native events must not interrupt the other listeners.
        .handleError((Object _) {});
  }

  // Some devices stop delivering Visualizer callbacks without changing the
  // audio session. Recreate that capture after a stall, without remounting
  // either visualizer; stream forwarding awaits the old native release first.
  static Stream<dynamic> _recoveringSessionFrames(int session) {
    late final StreamController<dynamic> controller;
    StreamSubscription<dynamic>? sub;
    Timer? retry;
    var failures = 0;
    var cancelled = false;

    void attach() {
      if (cancelled) return;
      var failed = false;
      sub = _watchedSessionFrames(session).listen(
        (event) {
          failures = 0;
          if (!controller.isClosed) controller.add(event);
        },
        onError: (Object error, StackTrace stack) {
          failed = true;
          // One Visualizer error must not kill the precise reading, but
          // a broken one must not be recreated forever either.
          if (++failures >= 5) {
            if (!controller.isClosed) {
              controller.addError(error, stack);
              unawaited(controller.close());
            }
            return;
          }
          retry = Timer(const Duration(milliseconds: 250), attach);
        },
        onDone: () {
          // An error already scheduled its retry (or gave up) above.
          if (failed) return;
          failures = 0;
          retry = Timer(const Duration(milliseconds: 250), attach);
        },
      );
    }

    controller = StreamController<dynamic>(
      onListen: attach,
      onCancel: () async {
        cancelled = true;
        retry?.cancel();
        await sub?.cancel();
      },
    );
    return controller.stream;
  }

  /// Watches [_sessionFrames] with a repeating stall watchdog so pausing for
  /// >= 2s never permanently disarms recovery on resume.
  static Stream<dynamic> _watchedSessionFrames(int session) {
    late final StreamController<dynamic> controller;
    StreamSubscription<dynamic>? sub;
    Timer? watchdog;
    var lastActivity = DateTime.now();

    controller = StreamController<dynamic>(
      onListen: () {
        lastActivity = DateTime.now();
        sub = _sessionFrames(session).listen(
          (event) {
            lastActivity = DateTime.now();
            if (!controller.isClosed) controller.add(event);
          },
          onError: (Object error, StackTrace stack) {
            watchdog?.cancel();
            if (!controller.isClosed) {
              controller.addError(error, stack);
              unawaited(controller.close());
            }
          },
          onDone: () {
            watchdog?.cancel();
            if (!controller.isClosed) unawaited(controller.close());
          },
        );
        watchdog = Timer.periodic(const Duration(milliseconds: 500), (_) {
          if (!audioHandler.playbackState.value.playing) {
            lastActivity = DateTime.now();
            return;
          }
          if (DateTime.now().difference(lastActivity) >=
              const Duration(seconds: 2)) {
            watchdog?.cancel();
            unawaited(sub?.cancel());
            if (!controller.isClosed) unawaited(controller.close());
          }
        });
      },
      onCancel: () {
        watchdog?.cancel();
        return sub?.cancel();
      },
    );
    return controller.stream;
  }

  /// A single-subscription channel so cancel() waits for the native release.
  /// EventChannel's broadcast controller discards its async cancellation.
  static Stream<dynamic> _sessionFrames(int session) {
    late final StreamController<dynamic> controller;
    final messenger = ServicesBinding.instance.defaultBinaryMessenger;
    controller = StreamController<dynamic>(
      onListen: () {
        messenger.setMessageHandler(_frames.name, (data) async {
          if (data == null) {
            unawaited(controller.close());
          } else {
            try {
              controller.add(_frames.codec.decodeEnvelope(data));
            } on PlatformException catch (error, stack) {
              controller.addError(error, stack);
            }
          }
          return null;
        });
        unawaited(
          _frames.invokeMethod<void>('listen', session).catchError((
            Object error,
            StackTrace stack,
          ) {
            if (!controller.isClosed) controller.addError(error, stack);
          }),
        );
      },
      onCancel: () async {
        messenger.setMessageHandler(_frames.name, null);
        await _frames.invokeMethod<void>('cancel');
      },
    );
    return controller.stream;
  }

  /// The shared reader owns the named filter. The engine carries it to
  /// replacement players until the reader stops.
  static Stream<_Frame> _mpvFrames() {
    Timer? timer;
    late final StreamController<_Frame> controller;
    var polling = false;
    var cancelled = false;

    double amplitude(Map<String, dynamic> values, String key) {
      final db = double.tryParse('${values[key] ?? ''}') ?? -120;
      return db.isFinite ? pow(10, db / 20).toDouble() : 0;
    }

    Future<void> poll() async {
      if (polling || cancelled || !audioHandler.playbackState.value.playing)
        return;
      final player = MediaKitPlayer.latest;
      if (player == null) return;
      polling = true;
      try {
        final text = await player.getMpvProperty('af-metadata/$_label');
        if (cancelled || !text.contains('lavfi.')) return;
        final values = jsonDecode(text) as Map<String, dynamic>;
        controller.add((
          loud:
              (amplitude(values, 'lavfi.astats.1.RMS_level') +
                  amplitude(values, 'lavfi.astats.2.RMS_level')) /
              2,
          bands: [
            for (var channel = 3; channel < 3 + bandCount; channel++)
              amplitude(values, 'lavfi.astats.$channel.RMS_level'),
          ],
        ));
      } catch (_) {
        // A source may release its engine while a read is pending. The
        // next poll reads from the current engine.
      } finally {
        polling = false;
      }
    }

    controller = StreamController(
      onListen: () {
        unawaited(JustAudioMediaKit.setNamedAudioFilter(_label, _bandsFilter));
        timer = Timer.periodic(const Duration(milliseconds: 33), (_) {
          unawaited(poll());
        });
      },
      onCancel: () {
        cancelled = true;
        timer?.cancel();
        return JustAudioMediaKit.setNamedAudioFilter(_label, null);
      },
    );
    return controller.stream;
  }
}

/// Turns raw readings into 0–1 levels that suit any song: each band is
/// measured against its own recent peak, which decays, so quiet songs and
/// quiet treble still move; a band far below the song's loudness stays low.
/// A beat is the low bands rising above their recent average.
/// Below this a peak stops decaying: hours of silence must not divide by zero.
const _peakFloor = 1e-6;

class _Normalizer {
  double _loudPeak = 1e-4;
  final _bandPeaks = List<double>.filled(AudioLevels.bandCount, 1e-4);
  double _lastLow = 0;
  double _riseAverage = 0;
  double _risePeak = 1e-4;

  /// The first reading of a song is no peak: taken as one it reads every band
  /// as full, and the bars jump. Its peaks start a little above it.
  bool _primed = false;

  AudioLevel call(_Frame frame) {
    if (!_primed && frame.loud > 0) {
      _primed = true;
      _loudPeak = max(_loudPeak, frame.loud * 1.6);
      for (
        var i = 0;
        i < AudioLevels.bandCount && i < frame.bands.length;
        i++
      ) {
        _bandPeaks[i] = max(_bandPeaks[i], frame.bands[i] * 1.6);
      }
    }
    _loudPeak = max(frame.loud, max(_loudPeak * 0.997, _peakFloor));
    final bands = <double>[];
    for (var i = 0; i < AudioLevels.bandCount; i++) {
      final value = i < frame.bands.length ? frame.bands[i] : 0.0;
      _bandPeaks[i] = max(value, max(_bandPeaks[i] * 0.996, _peakFloor));
      final relative = (value / _bandPeaks[i]).clamp(0.0, 1.0);
      final presence = (value / (_loudPeak * 0.02)).clamp(0.0, 1.0);
      bands.add(sqrt(relative) * presence);
    }

    final low = frame.bands.isEmpty
        ? frame.loud
        : frame.bands.take(2).fold<double>(0, (a, b) => a + b);
    final rise = max(0, low - _lastLow).toDouble();
    _lastLow = low;
    _risePeak = max(rise, _risePeak * 0.99);
    _riseAverage += (rise - _riseAverage) * 0.1;
    final onset = ((rise - _riseAverage) / max(_risePeak - _riseAverage, 1e-6))
        .clamp(0.0, 1.0);

    return (
      loud: sqrt((frame.loud / _loudPeak).clamp(0.0, 1.0)),
      onset: sqrt(onset),
      bands: bands,
    );
  }
}
