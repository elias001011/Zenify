import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/data_manager.dart';

/// Bytes of a real Hive box holding [entries], as `_replaceHiveFile` would
/// have written to `.restore.tmp` or renamed aside to `.restore.bak`.
Future<Uint8List> _boxBytes(
  Directory seedDir,
  String boxName,
  Map<String, dynamic> entries,
) async {
  Hive.init(seedDir.path);
  final box = await Hive.openBox(boxName);
  await box.putAll(entries);
  await box.flush();
  final bytes = await File(box.path!).readAsBytes();
  await Hive.close();
  return bytes;
}

void main() {
  late Directory root;
  late Directory appDir;
  var seedCount = 0;

  Future<Uint8List> library(String ytid) =>
      _boxBytes(Directory('${root.path}/seed${seedCount++}'), 'user', {
        'likedSongs': [
          {'ytid': ytid, 'title': 'Song $ytid'},
        ],
      });

  File appFile(String name) => File('${appDir.path}/$name');

  /// What startup does: recover, then open the boxes.
  Future<Box> openUser() async {
    Hive.init(appDir.path);
    await recoverInterruptedRestore(appDir.path);
    return Hive.openBox('user');
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zenify_restore_crash');
    appDir = await Directory('${root.path}/app').create();
  });
  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  // The process died after `_replaceHiveFile` renamed the live library to
  // `.restore.bak` and before the restored file took its place.
  test('recovers the library left as .restore.bak', () async {
    await appFile('user.hive.restore.bak')
        .writeAsBytes(await library('kept'), flush: true);

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'kept');
    expect(await appFile('user.hive.restore.bak').exists(), isFalse);
  });

  test('completes the restore from .restore.tmp, keeping the .bak', () async {
    final previous = await library('previous');
    await appFile('user.hive.restore.bak').writeAsBytes(previous);
    await appFile('user.hive.restore.tmp')
        .writeAsBytes(await library('restored'));

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'restored');
    expect(await appFile('user.hive.restore.tmp').exists(), isFalse);
    // Not deleted behind the user's back; the next restore replaces it.
    expect(await appFile('user.hive.restore.bak').readAsBytes(), previous);
  });

  test('recovers from .restore.tmp alone', () async {
    await appFile('user.hive.restore.tmp')
        .writeAsBytes(await library('restored'));

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'restored');
  });

  test('never overwrites a box file that is already there', () async {
    final current = await library('current');
    final bak = await library('previous');
    final tmp = await library('restored');
    await appFile('user.hive').writeAsBytes(current);
    await appFile('user.hive.restore.bak').writeAsBytes(bak);
    await appFile('user.hive.restore.tmp').writeAsBytes(tmp);

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'current');
    expect(await appFile('user.hive.restore.bak').readAsBytes(), bak);
    expect(await appFile('user.hive.restore.tmp').readAsBytes(), tmp);
  });

  // A startup without recovery already opened the missing box, leaving the
  // zero-byte file Hive creates; the copies are still beside it.
  test('recovers over the zero-byte box an earlier startup created', () async {
    await appFile('user.hive').writeAsBytes(const []);
    await appFile('user.hive.restore.bak').writeAsBytes(await library('kept'));

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'kept');
  });

  test('falls back to the .bak when the .tmp is cut off', () async {
    final restored = await library('restored');
    final cutOff = Uint8List.sublistView(restored, 0, restored.length - 2);
    await appFile('user.hive.restore.tmp').writeAsBytes(cutOff);
    await appFile('user.hive.restore.bak')
        .writeAsBytes(await library('previous'));

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'previous');
    expect(await appFile('user.hive.restore.tmp').readAsBytes(), cutOff);
  });

  test('an empty .tmp does not complete over a valid .bak', () async {
    // A whole Hive log with nothing left in it: not a backup worth
    // completing, unlike the .bak, which was the live library.
    final seedDir = Directory('${root.path}/seed${seedCount++}');
    Hive.init(seedDir.path);
    final seed = await Hive.openBox('user');
    await seed.put('likedSongs', const []);
    await seed.delete('likedSongs');
    await seed.flush();
    final emptied = await File(seed.path!).readAsBytes();
    await Hive.close();
    expect(emptied, isNotEmpty);

    await appFile('user.hive.restore.tmp').writeAsBytes(emptied);
    await appFile('user.hive.restore.bak')
        .writeAsBytes(await library('previous'));

    final box = await openUser();

    expect(box.get('likedSongs').single['ytid'], 'previous');
  });

  test('a corrupt .bak is left alone and the box opens empty', () async {
    final corrupt = Uint8List.fromList([1, 2, 3, 4, 5]);
    await appFile('user.hive.restore.bak').writeAsBytes(corrupt);

    final box = await openUser();

    expect(box.isEmpty, isTrue);
    expect(await appFile('user.hive.restore.bak').readAsBytes(), corrupt);
  });

  test('an empty .bak is not renamed into place', () async {
    await appFile('user.hive.restore.bak').writeAsBytes(const []);

    final box = await openUser();

    expect(box.isEmpty, isTrue);
    expect(await appFile('user.hive.restore.bak').exists(), isTrue);
  });

  test('a corrupt box file that is present is not overwritten', () async {
    final corrupt = Uint8List.fromList([1, 2, 3, 4, 5]);
    await appFile('user.hive').writeAsBytes(corrupt);
    await appFile('user.hive.restore.bak')
        .writeAsBytes(await library('previous'));

    Hive.init(appDir.path);
    await recoverInterruptedRestore(appDir.path);

    expect(await appFile('user.hive').readAsBytes(), corrupt);
    expect(await appFile('user.hive.restore.bak').exists(), isTrue);
  });

  test('recovers settings too, and tolerates no copies at all', () async {
    final settings = await _boxBytes(
      Directory('${root.path}/seed${seedCount++}'),
      'settings',
      {'theme': 'dark'},
    );
    await appFile('settings.hive.restore.bak').writeAsBytes(settings);

    Hive.init(appDir.path);
    await recoverInterruptedRestore(appDir.path);
    final settingsBox = await Hive.openBox('settings');
    final userBox = await Hive.openBox('user');

    expect(settingsBox.get('theme'), 'dark');
    expect(userBox.isEmpty, isTrue);
  });
}
