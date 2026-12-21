part of 'zenify_connect_service.dart';

const _protocol = 'zenify-connect-v1';
const _maxMessageBytes = 1024 * 1024;
const _maxStateEnvelopeBytes = 2048;
const _stateAuthScheme = 'ZenifyConnect ';
const _maxDiscoveryBytes = 512;
const _maxPairings = 32;
const _maxIntMilliseconds = 7 * 24 * 60 * 60 * 1000;
const _ioTimeout = Duration(seconds: 5);
const _approvalTimeout = Duration(seconds: 25);
const _handoffTimeout = Duration(seconds: 30);
const _receiverHandoffTimeout = Duration(seconds: 24);

/// A load that never answers must not hold the receiver's serial queue.
Never _handoffTimedOut() =>
    throw const ZenifyConnectException('handoff_timeout');
const _peerLifetime = Duration(seconds: 10);

// Doubles as the tolerated clock skew between paired devices: at
// 2 minutes a PC with an unsynced clock could pair but never connect.
// The nonce cap covers HTTP v1 polling (1 request/s) retained for the
// whole window even when the sender clock runs ahead.
const _replayLifetime = Duration(minutes: 10);
const _maxNoncesPerPeer = 2048;
final _random = Random.secure();
final _cipher = AesGcm.with256bits();
final _exchange = X25519();
final _idPattern = RegExp(r'^[A-Za-z0-9_-]{22}$');
final _youtubeIdPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');
final _invisibleCharacters = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]',
);

String _newId() =>
    base64UrlEncode(List.generate(16, (_) => _random.nextInt(256)))
        .replaceAll('=', '');

bool _isId(Object? value) => value is String && _idPattern.hasMatch(value);

bool _isLanAddress(InternetAddress address, {required bool allowLoopback}) {
  if (address.type != InternetAddressType.IPv4) return false;
  if (address.isLoopback) return allowLoopback;
  final bytes = address.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254);
}

String _boundedText(Object? value, int limit) {
  if (value is! String) return '';
  return String.fromCharCodes(
    value.replaceAll(_invisibleCharacters, '').trim().runes.take(limit),
  );
}

String _deviceName(Object? name) {
  final clean = _boundedText(name, 48);
  return clean.isEmpty ? 'Zenify' : clean;
}

Map<String, dynamic> _jsonObject(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Expected a Zenify Connect object');
  }
  return value;
}

Uint8List _binary(Object? value, {required int maxLength, int? exactLength}) {
  if (value is! String || value.length > ((maxLength + 2) ~/ 3) * 4) {
    throw const FormatException('Invalid Zenify Connect encoding');
  }
  final bytes = base64Url.decode(value);
  if (bytes.length > maxLength ||
      (exactLength != null && bytes.length != exactLength)) {
    throw const FormatException('Invalid Zenify Connect encoding length');
  }
  return bytes;
}

Future<({String key, String code})> _pairingKey(
  SimpleKeyPair localKey,
  String otherKey,
  String context,
) async {
  final shared = await _exchange.sharedSecretKey(
    keyPair: localKey,
    remotePublicKey: SimplePublicKey(
      _binary(otherKey, maxLength: 32, exactLength: 32),
      type: KeyPairType.x25519,
    ),
  );
  final sharedBytes = await shared.extractBytes();
  if (sharedBytes.every((byte) => byte == 0)) {
    throw const FormatException('Invalid Zenify Connect pairing key');
  }
  final derived = await Hkdf(
    hmac: Hmac.sha256(),
    outputLength: 36,
  ).deriveKey(secretKey: SecretKey(sharedBytes), info: utf8.encode(context));
  final bytes = Uint8List.fromList(await derived.extractBytes());
  final digits = ByteData.sublistView(bytes, 32).getUint32(0) % 1000000;
  return (
    key: base64UrlEncode(bytes.sublist(0, 32)),
    code: digits.toString().padLeft(6, '0'),
  );
}

Future<Map<String, dynamic>> _seal(
  String key,
  Map<String, dynamic> message,
  String context,
) async {
  final bytes = utf8.encode(jsonEncode(message));
  if (bytes.length > _maxMessageBytes ~/ 2) {
    throw const ZenifyConnectException('message_too_large');
  }
  final box = await _cipher.encrypt(
    bytes,
    secretKey: SecretKey(_binary(key, maxLength: 32, exactLength: 32)),
    aad: utf8.encode(context),
  );
  return {
    'nonce': base64UrlEncode(box.nonce),
    'cipher': base64UrlEncode(box.cipherText),
    'mac': base64UrlEncode(box.mac.bytes),
  };
}

Future<Map<String, dynamic>> _open(
  String key,
  Object? value,
  String context,
) async {
  final box = _jsonObject(value);
  final clear = await _cipher.decrypt(
    SecretBox(
      _binary(box['cipher'], maxLength: _maxMessageBytes ~/ 2),
      nonce: _binary(box['nonce'], maxLength: 12, exactLength: 12),
      mac: Mac(_binary(box['mac'], maxLength: 16, exactLength: 16)),
    ),
    secretKey: SecretKey(_binary(key, maxLength: 32, exactLength: 32)),
    aad: utf8.encode(context),
  );
  return _jsonObject(jsonDecode(utf8.decode(clear)));
}

int _milliseconds(Object? value) {
  if (value is! int || value < 0 || value > _maxIntMilliseconds) {
    throw const FormatException('Invalid Zenify Connect playback position');
  }
  return value;
}

List<Map<String, dynamic>> _queue(Object? value) {
  if (value is! List ||
      value.isEmpty ||
      value.length > ZenifyConnectService.maxQueueItems) {
    throw const FormatException('Invalid Zenify Connect queue');
  }
  return [for (final entry in value) _track(_jsonObject(entry))];
}

/// A cover the receiver may fetch: https, on a host YouTube or Spotify serves
/// covers from.
String? _coverUrl(Object? value) {
  if (value is! String || value.length > 512) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort) {
    return null;
  }
  final host = uri.host.toLowerCase();
  const hosts = [
    'googleusercontent.com',
    'ggpht.com',
    'ytimg.com',
    'img.youtube.com',
    'i.scdn.co',
  ];
  return hosts.any((known) => host == known || host.endsWith('.$known'))
      ? value
      : null;
}

Map<String, dynamic> _track(Map<String, dynamic> track) {
  final id = track['ytid'];
  if (id is! String || !_youtubeIdPattern.hasMatch(id)) {
    throw const FormatException('Zenify Connect requires a YouTube video ID');
  }
  final duration = track['duration'];
  return {
    'ytid': id,
    'title': _boundedText(track['title'], 96),
    'artist': _boundedText(track['artist'], 64),
    'album': _boundedText(track['album'], 64),
    if (_coverUrl(track['image']) case final image?) 'image': image,
    if (duration is num &&
        duration.isFinite &&
        duration >= 0 &&
        duration <= 604800)
      'duration': duration.toInt(),
  };
}

Future<Map<String, dynamic>> _readObject(Stream<List<int>> body) {
  final result = Completer<Map<String, dynamic>>();
  final bytes = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> subscription;
  void fail(Object error, [StackTrace? stack]) {
    if (result.isCompleted) return;
    result.completeError(error, stack);
    unawaited(subscription.cancel());
  }

  final timer = Timer(_ioTimeout, () => fail(TimeoutException('Request body')));
  subscription = body.listen(
    (chunk) {
      if (bytes.length + chunk.length > _maxMessageBytes) {
        fail(const ZenifyConnectException('message_too_large'));
      } else {
        bytes.add(chunk);
      }
    },
    onError: fail,
    onDone: () {
      if (result.isCompleted) return;
      try {
        result.complete(
          _jsonObject(jsonDecode(utf8.decode(bytes.takeBytes()))),
        );
      } on Object catch (error, stack) {
        result.completeError(error, stack);
      }
    },
  );
  return result.future.whenComplete(timer.cancel);
}
