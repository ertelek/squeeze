import 'dart:io';
import 'package:er_squeeze/services/file_integrity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only a verified copy and matching original permit removal', () {
    bool check(String? expected, String? actual, bool verified, bool album) =>
        FileIntegrity.canRemoveOriginal(
          expectedSource: expected,
          currentSource: actual,
          replacementVerified: verified,
          sameAlbum: album,
        );
    expect(check('a', 'a', true, true), isTrue);
    expect(check(null, 'a', true, true), isFalse);
    expect(check('a', 'b', true, true), isFalse);
    expect(check('a', 'a', false, true), isFalse);
    expect(check('a', 'a', true, false), isFalse);
  });

  test('same-size changes and zero-length outputs are rejected', () async {
    final directory = await Directory.systemTemp.createTemp('integrity');
    try {
      final file = File('${directory.path}/video');
      await file.writeAsBytes([1, 2, 3]);
      final digest = await FileIntegrity.digest(file);
      expect(await FileIntegrity.matches(file, 3, digest), isTrue);
      await file.writeAsBytes([1, 2, 4]);
      expect(await FileIntegrity.matches(file, 3, digest), isFalse);
      await file.writeAsBytes([]);
      expect(await FileIntegrity.matches(file, 0, digest), isFalse);
    } finally {
      await directory.delete(recursive: true);
    }
  });
}
