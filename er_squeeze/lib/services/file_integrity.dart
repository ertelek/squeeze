import 'dart:io';
import 'package:crypto/crypto.dart';

class FileIntegrity {
  static Future<String> digest(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  static Future<bool> matches(File file, int bytes, String digest) async {
    try {
      return bytes > 0 &&
          await file.length() == bytes &&
          await FileIntegrity.digest(file) == digest;
    } catch (_) {
      return false;
    }
  }

  static bool canRemoveOriginal({
    required String? expectedSource,
    required String? currentSource,
    required bool replacementVerified,
    required bool sameAlbum,
  }) =>
      replacementVerified &&
      sameAlbum &&
      expectedSource != null &&
      expectedSource.isNotEmpty &&
      currentSource == expectedSource;
}
