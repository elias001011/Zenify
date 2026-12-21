import 'package:flutter_test/flutter_test.dart';
import 'package:musify/localization/app_localizations_en.dart';
import 'package:musify/localization/app_localizations_es.dart';

void main() {
  test('Spanish local sync messages are not left in English', () {
    final es = AppLocalizationsEs();
    final en = AppLocalizationsEn();
    expect(es.syncIsOff, isNot(en.syncIsOff));
    expect(es.syncVisible, isNot(en.syncVisible));
    expect(es.syncNoDevices, isNot(en.syncNoDevices));
    expect(es.syncErrorUpdate, isNot(en.syncErrorUpdate));
    expect(es.syncIsOff, contains('Zenify'));
    expect(es.syncNoDevices, contains('Zenify'));
    expect(es.syncErrorUpdate, contains('Zenify'));
  });
}
