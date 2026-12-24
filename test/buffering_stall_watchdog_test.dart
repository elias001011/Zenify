// The observes are separated by awaits, so they cannot cascade.
// ignore_for_file: cascade_invocations

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/buffering_stall_watchdog.dart';

void main() {
  group('BufferingStallWatchdog', () {
    testWidgets('a dead source stuck in buffering stalls once', (tester) async {
      var stalls = 0;
      final watchdog = BufferingStallWatchdog(
        read: () => (position: Duration.zero, bufferedPosition: Duration.zero),
        onStall: () => stalls++,
      );

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 14));
      expect(stalls, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(stalls, 1);
      await tester.pump(const Duration(minutes: 1));
      expect(stalls, 1);
    });

    testWidgets('buffering that keeps loading does not stall', (tester) async {
      var stalls = 0;
      var buffered = Duration.zero;
      final watchdog = BufferingStallWatchdog(
        read: () => (position: Duration.zero, bufferedPosition: buffered),
        onStall: () => stalls++,
      );

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 10));
      buffered = const Duration(seconds: 20);
      await tester.pump(const Duration(seconds: 10));
      expect(stalls, 0);
      // Loading stopped after that: one full quiet window stalls.
      await tester.pump(const Duration(seconds: 15));
      expect(stalls, 1);
    });

    testWidgets('seeking back while buffering is not a stall', (tester) async {
      var stalls = 0;
      var position = const Duration(minutes: 2);
      var buffered = const Duration(minutes: 2, seconds: 5);
      final watchdog = BufferingStallWatchdog(
        read: () => (position: position, bufferedPosition: buffered),
        onStall: () => stalls++,
      );

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 10));
      // Slow network, user seeks back: both positions move backwards.
      position = const Duration(seconds: 30);
      buffered = const Duration(seconds: 32);
      await tester.pump(const Duration(seconds: 10));
      expect(stalls, 0);
      // Still dead after that: one full quiet window stalls.
      await tester.pump(const Duration(seconds: 15));
      expect(stalls, 1);
    });

    testWidgets('a failed source stalls sooner, and only once', (tester) async {
      var stalls = 0;
      var buffered = const Duration(seconds: 40);
      final watchdog = BufferingStallWatchdog(
        read: () => (position: Duration.zero, bufferedPosition: buffered),
        onStall: () => stalls++,
      );

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 1));
      watchdog.observe(playing: true, buffering: false, failed: true);
      // The buffer goes away with the source: that is not loading.
      buffered = Duration.zero;
      await tester.pump(const Duration(seconds: 2));
      expect(stalls, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(stalls, 1);
      await tester.pump(const Duration(minutes: 1));
      expect(stalls, 1);
    });

    testWidgets('pause and ready cancel the watchdog', (tester) async {
      var stalls = 0;
      final watchdog = BufferingStallWatchdog(
        read: () => (position: Duration.zero, bufferedPosition: Duration.zero),
        onStall: () => stalls++,
      );

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 10));
      watchdog.observe(playing: false, buffering: true);
      await tester.pump(const Duration(minutes: 1));
      expect(stalls, 0);

      watchdog.observe(playing: true, buffering: true);
      await tester.pump(const Duration(seconds: 10));
      watchdog.observe(playing: true, buffering: false);
      await tester.pump(const Duration(minutes: 1));
      expect(stalls, 0);
    });
  });
}
