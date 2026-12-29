import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/widgets/song_artwork.dart';

Future<Uint8List> _png(int w, int h, Rect content) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
    ..drawRect(
      Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      Paint()..color = const Color(0xFF000000),
    )
    ..drawRect(content, Paint()..color = const Color(0xFFFF0000));
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  test('only the letterboxed YouTube thumbnails are reframed', () {
    for (final name in ['default', 'hqdefault', 'sddefault']) {
      expect(
        isLetterboxedThumbnail('https://i.ytimg.com/vi/abc/$name.jpg'),
        isTrue,
        reason: name,
      );
    }
    for (final url in [
      'https://i.ytimg.com/vi/abc/mqdefault.jpg',
      'https://i.ytimg.com/vi/abc/maxresdefault.jpg',
      'https://example.com/default.jpg',
      '',
    ]) {
      expect(isLetterboxedThumbnail(url), isFalse, reason: url);
    }
  });

  testWidgets(
    'the low-res letterboxed cover frames like the downloaded wide one',
    (tester) async {
      // default.jpg is 120x90 with the 16:9 picture letterboxed inside;
      // the downloaded cover is the same picture at 1280x720, no bars.
      final low = await tester.runAsync(
        () => _png(120, 90, const Rect.fromLTWH(30, 11.25, 60, 67.5)),
      );
      final high = await tester.runAsync(
        () => _png(1280, 720, const Rect.fromLTWH(320, 0, 640, 720)),
      );
      final key = GlobalKey();

      Future<List<String>> sample(Widget child) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: RepaintBoundary(
                key: key,
                child: SizedBox(width: 100, height: 100, child: child),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pump();
        await tester.pump();
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(boundary.toImage);
        final data = await tester.runAsync(() => image!.toByteData());
        final bytes = data!.buffer.asUint8List();
        String at(int x, int y) => bytes[(y * 100 + x) * 4] > 200 ? 'R' : '.';
        return [
          for (final y in [2, 10, 25, 50, 75, 90, 97])
            [for (var x = 0; x < 100; x += 5) at(x, y)].join(),
        ];
      }

      final online = await sample(
        FramedCover(
          letterboxed: true,
          child: Image.memory(low!, fit: BoxFit.cover, width: 100, height: 100),
        ),
      );
      final downloaded = await sample(
        FramedCover(
          letterboxed: false,
          child: Image.memory(
            high!,
            fit: BoxFit.cover,
            width: 100,
            height: 100,
          ),
        ),
      );
      expect(online, downloaded);
      // The picture fills the square: no letterbox bars survive.
      expect(online.first, contains('R'));
      expect(online.last, contains('R'));
    },
  );
}
