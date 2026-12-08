part of 'zenify_connect_service.dart';

/// Encrypted, authenticated bidirectional WebSocket transport for Zenify Connect.
///
/// Uses the same X25519/HKDF-derived AES-256-GCM pairing key as the HTTP
/// transport, binding every frame to a monotonic per-direction sequence number
/// and the upgrade handshake nonce so replays and reordering are rejected.
class ZenifyConnectLink {
  ZenifyConnectLink._({
    required this._socket,
    required this._key,
    required this._sessionId,
    required bool isClient,
    this._onMessage,
    this._onClosed,
  }) : _sendDir = isClient ? 'c2s' : 's2c',
       _recvDir = isClient ? 's2c' : 'c2s' {
    _socket.pingInterval = const Duration(seconds: 20);
    _subscription = _socket.listen(
      _handleRaw,
      onError: (_) => _finish(),
      onDone: () => unawaited(_recvTail.whenComplete(_finish)),
      cancelOnError: true,
    );
  }

  final WebSocket _socket;
  final String _key;
  final String _sessionId;
  final String _sendDir;
  final String _recvDir;
  final void Function(Map<String, dynamic> message)? _onMessage;
  final void Function()? _onClosed;

  final _pending = <String, Completer<Map<String, dynamic>>>{};
  final _statesController = StreamController<ZenifyConnectState>.broadcast();
  final _endedController = StreamController<String>.broadcast();
  late final StreamSubscription<dynamic> _subscription;

  Future<void> _sendTail = Future.value();
  Future<void> _recvTail = Future.value();
  int _outSeq = 0;
  int _expectedInSeq = 0;
  bool _closed = false;
  bool endedByPeer = false;
  String? endReason;

  bool get isClosed => _closed;
  Stream<ZenifyConnectState> get states => _statesController.stream;
  Stream<String> get ended => _endedController.stream;

  String _aad(String dir, int seq) => '$_protocol|ws|$_sessionId|$dir|$seq';

  /// Sends a fire-and-forget encrypted frame (used for state pushes and replies).
  Future<void> send(Map<String, dynamic> message) {
    if (_closed) return Future.value();
    final result = _sendTail.then((_) async {
      if (_closed) return;
      final seq = _outSeq;
      final box = await _seal(_key, message, _aad(_sendDir, seq));
      if (_closed) return;
      _outSeq = seq + 1;
      _socket.add(jsonEncode({'seq': seq, 'box': box}));
    });
    _sendTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Sends a request frame and waits for the matching encrypted `reply` frame.
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> payload, {
    Duration timeout = _ioTimeout,
  }) async {
    if (_closed) throw const ZenifyConnectException('disconnected');
    final reqId = _newId();
    final completer = Completer<Map<String, dynamic>>();
    _pending[reqId] = completer;
    final timer = Timer(timeout, () {
      if (_pending.remove(reqId) != null && !completer.isCompleted) {
        completer.completeError(const ZenifyConnectException('timeout'));
      }
    });
    try {
      await send({...payload, 'reqId': reqId});
      return await completer.future;
    } catch (_) {
      _pending.remove(reqId);
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  void _handleRaw(dynamic raw) {
    if (_closed) return;
    if (raw is! String || raw.length > _maxMessageBytes) {
      unawaited(close());
      return;
    }
    _recvTail = _recvTail.then((_) => _processFrame(raw)).catchError((
      Object _,
      StackTrace _,
    ) {
      unawaited(close());
    });
  }

  Future<void> _processFrame(String raw) async {
    if (_closed) return;
    final outer = _jsonObject(jsonDecode(raw));
    final seq = outer['seq'];
    if (seq is! int || seq != _expectedInSeq) {
      throw const FormatException('Unexpected Zenify Connect frame sequence');
    }
    _expectedInSeq++;
    final message = await _open(_key, outer['box'], _aad(_recvDir, seq));
    if (_closed) return;

    if (_onMessage != null) {
      _onMessage(message);
      return;
    }

    final type = message['type'];
    if (type == 'reply') {
      final reqId = message['reqId'];
      if (reqId is! String) return;
      final completer = _pending.remove(reqId);
      if (completer == null || completer.isCompleted) return;
      if (message['ok'] == true) {
        completer.complete(message);
      } else {
        final code = message['error'];
        completer.completeError(
          ZenifyConnectException(
            code is String && code.length <= 40 ? code : 'request_failed',
          ),
        );
      }
    } else if (type == 'state') {
      final stateMap = message['state'];
      if (stateMap is Map<String, dynamic>) {
        final parsed = ZenifyConnectState.fromMap(stateMap);
        if (!_statesController.isClosed) _statesController.add(parsed);
      }
    } else if (type == 'ended') {
      endedByPeer = true;
      final reason = message['reason'] is String
          ? message['reason'] as String
          : 'stopped';
      endReason = reason;
      if (!_endedController.isClosed) _endedController.add(reason);
      unawaited(close());
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _finish();
    try {
      await _socket.close();
    } on Object {
      // Ignore transport close errors on an already dropped socket.
    }
  }

  void _finish() {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription.cancel());
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(const ZenifyConnectException('disconnected'));
      }
    }
    _pending.clear();
    if (!_statesController.isClosed) unawaited(_statesController.close());
    if (!_endedController.isClosed) unawaited(_endedController.close());
    _onClosed?.call();
  }
}
