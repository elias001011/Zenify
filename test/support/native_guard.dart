import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

/// Runs a native cleanup [step] with a deadline.
///
/// package:test puts no deadline on teardown (`tearDown`/`addTearDown`,
/// `tearDownAll`/`setUpAll`): if the test body already timed out because a
/// native load is stuck holding the player's lock, a cleanup that waits on
/// that same lock (release/dispose/stop) waits forever and the whole test
/// file hangs with it. Bounding each cleanup step turns that silent hang
/// into a named failure after 15s, so the file can move on to the next
/// test; the per-file limit in tool/ci/native_audio_tests.sh is the
/// backstop if even that is not enough.
Future<void> bounded(
  String name,
  FutureOr<void> Function() step, {
  Duration limit = const Duration(seconds: 15),
}) {
  final done = Completer<void>();
  final timer = Timer(limit, () {
    if (!done.isCompleted) {
      done.completeError(
        TestFailure(
          '$name did not finish within ${limit.inSeconds}s: '
          'the native player is stuck',
        ),
      );
    }
  });
  // A step that finishes (or fails) after the deadline must not surface as
  // an unhandled async error and take the rest of the file down with it.
  Future<void>.sync(step).then(
    (_) {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    },
    onError: (Object error, StackTrace stackTrace) {
      timer.cancel();
      if (!done.isCompleted) done.completeError(error, stackTrace);
    },
  );
  return done.future;
}
