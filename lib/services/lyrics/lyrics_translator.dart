import 'dart:convert';

import 'package:http/http.dart' as http;

/// Translates lyric lines on demand using the public translate endpoint,
/// caching results in memory and deduplicating concurrent requests.
class LyricsTranslator {
  static const _maxCacheEntries = 40;
  static const _maxChunkChars = 1400;
  static const _maxEncodedQueryChars = 5500;
  static const _maxRequests = 24;
  static const _timeout = Duration(seconds: 12);

  static final _cache = <String, List<String?>>{};
  static final _inFlight =
      <
        String,
        ({Future<List<String?>?> result, List<bool Function()?> callers})
      >{};

  /// Returns a cached translation synchronously if already available.
  static List<String?>? cached(String cacheKey, String targetLanguage) =>
      _cache['${_languageCode(targetLanguage)}::$cacheKey'];

  static String _languageCode(String value) => value.trim().toLowerCase();

  /// Translates [lines] into [targetLanguage] (e.g. `'pt'`, `'en'`, `'es'`).
  /// Lines whose translation matches the original are returned as `null` so
  /// identical text is not repeated underneath.
  static Future<List<String?>?> translate(
    List<String> lines, {
    required String targetLanguage,
    required String cacheKey,
    http.Client? client,
    bool Function()? shouldContinue,
  }) async {
    final lang = _languageCode(targetLanguage);
    if (lang.isEmpty || lines.isEmpty || shouldContinue?.call() == false) {
      return null;
    }
    final key = '$lang::$cacheKey';
    if (_cache[key] case final hit?) return hit;

    var flight = _inFlight[key];
    if (flight == null) {
      final callers = [shouldContinue];
      final future =
          _translateAll(
                List.of(lines),
                lang,
                client: client,
                // A reopened panel can still use a request already on the wire.
                shouldContinue: () =>
                    callers.any((check) => check?.call() != false),
              )
              .then((result) {
                if (result == null) return null;
                if (_cache.length >= _maxCacheEntries) {
                  _cache.remove(_cache.keys.first);
                }
                return _cache[key] = List.unmodifiable(result);
              })
              .whenComplete(() {
                _inFlight.remove(key);
              });
      flight = _inFlight[key] = (result: future, callers: callers);
    } else {
      flight.callers.add(shouldContinue);
    }
    final result = await flight.result;
    return shouldContinue?.call() == false ? null : result;
  }

  static Future<List<String?>?> _translateAll(
    List<String> lines,
    String targetLanguage, {
    http.Client? client,
    bool Function()? shouldContinue,
  }) async {
    final ownClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final result = List<String?>.filled(lines.length, null);
      final indices = <int>[];
      final chunk = <String>[];
      var chunkLen = 0;
      var encodedLen = 0;
      var requests = 0;

      Future<List<String>?> translateAligned(List<String> input) async {
        if (shouldContinue?.call() == false || requests >= _maxRequests) {
          return null;
        }
        requests++;
        final translated = await _translateChunk(
          input,
          targetLanguage,
          httpClient,
        );
        if (translated == null || shouldContinue?.call() == false) return null;
        final output = translated.split('\n');
        if (output.length == input.length) return output;
        if (input.length == 1) return [output.join(' ')];

        // A provider can reflow lines. Retry smaller groups instead of
        // shifting translations onto the wrong original lines.
        final middle = input.length ~/ 2;
        final first = await translateAligned(input.sublist(0, middle));
        if (first == null) return null;
        final second = await translateAligned(input.sublist(middle));
        if (second == null) return null;
        return [...first, ...second];
      }

      Future<bool> flush() async {
        if (chunk.isEmpty) return true;
        final translated = await translateAligned(chunk);
        if (translated == null) return false;
        for (var i = 0; i < indices.length; i++) {
          final original = chunk[i];
          final next = translated[i].trim();
          if (next.isNotEmpty && next.toLowerCase() != original.toLowerCase()) {
            result[indices[i]] = next;
          }
        }
        indices.clear();
        chunk.clear();
        chunkLen = 0;
        encodedLen = 0;
        return true;
      }

      for (var i = 0; i < lines.length; i++) {
        final text = lines[i].trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
        if (text.isEmpty || text == '♪') continue;
        final encoded = Uri.encodeQueryComponent(text).length;
        if (encoded > _maxEncodedQueryChars) continue;
        if (chunk.isNotEmpty &&
            (chunkLen + text.length + 1 > _maxChunkChars ||
                encodedLen + encoded + 3 > _maxEncodedQueryChars)) {
          if (!await flush()) return null;
        }
        indices.add(i);
        chunk.add(text);
        chunkLen += text.length + 1;
        encodedLen += encoded + 3;
      }
      if (!await flush()) return null;
      // Nothing actually changed: report failure instead of an empty success.
      if (result.every((line) => line == null)) return null;
      return result;
    } catch (_) {
      return null;
    } finally {
      if (ownClient) httpClient.close();
    }
  }

  static Future<String?> _translateChunk(
    List<String> chunk,
    String targetLanguage,
    http.Client client,
  ) async {
    final uri = Uri.https('translate.googleapis.com', '/translate_a/single', {
      'client': 'gtx',
      'sl': 'auto',
      'tl': targetLanguage,
      'dt': 't',
      'q': chunk.join('\n'),
    });
    final response = await client.get(uri).timeout(_timeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! List || decoded.isEmpty || decoded.first is! List) {
      return null;
    }
    final buffer = StringBuffer();
    for (final segment in decoded.first as List) {
      if (segment is List && segment.isNotEmpty && segment.first is String) {
        buffer.write(segment.first as String);
      }
    }
    final translated = buffer.toString().replaceAll('\r\n', '\n').trim();
    return translated.isEmpty ? null : translated;
  }
}
