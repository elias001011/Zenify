import 'package:flutter_multicast_lock/flutter_multicast_lock.dart';

/// The Android plugin owns one process-wide lock. Discovery clients hold
/// separate leases so stopping one discovery cannot release another's lock.
class LanMulticastLock {
  LanMulticastLock._();

  static final _platform = FlutterMulticastLock();
  static Future<void> _operations = Future.value();
  static int _leases = 0;
  bool _released = false;

  static Future<LanMulticastLock> acquire() async {
    await _serialize(() async {
      if (_leases == 0) await _platform.acquireMulticastLock();
      _leases++;
    });
    return LanMulticastLock._();
  }

  Future<void> release() {
    if (_released) return Future.value();
    _released = true;
    return _serialize(() async {
      if (--_leases == 0) await _platform.releaseMulticastLock();
    });
  }

  static Future<void> _serialize(Future<void> Function() operation) {
    final result = _operations.then((_) => operation());
    _operations = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}
