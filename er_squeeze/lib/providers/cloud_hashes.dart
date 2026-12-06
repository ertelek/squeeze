import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

class CloudHashes {
  static const blockSize = 4 * 1024 * 1024;
  static Future<String> dropbox(File file) async {
    final reader = await file.open();
    final blocks = <int>[];
    try {
      while (true) {
        final block = await reader.read(blockSize);
        if (block.isEmpty) break;
        blocks.addAll(sha256.convert(block).bytes);
      }
    } finally { await reader.close(); }
    return sha256.convert(blocks).toString();
  }

  static Future<String> quickXor(File file) async {
    final hash = List<int>.filled(20, 0);
    var bit = 0;
    var length = 0;
    await for (final chunk in file.openRead()) {
      for (final byte in chunk) {
        final index = bit ~/ 8;
        final shift = bit % 8;
        hash[index] ^= (byte << shift) & 255;
        if (shift != 0) hash[(index + 1) % 20] ^= byte >> (8 - shift);
        bit = (bit + 11) % 160;
        length++;
      }
    }
    for (var i = 0; i < 8; i++) {
      hash[12 + i] ^= (length >> (i * 8)) & 255;
    }
    return base64Encode(hash);
  }
  static Future<String> forFile(File file, String kind) async {
    switch (kind) {
      case 'dropbox': return dropbox(file);
      case 'quickxor': return quickXor(file);
      case 'sha1': return (await sha1.bind(file.openRead()).first).toString();
      case 'sha256': return (await sha256.bind(file.openRead()).first).toString();
      default: throw ArgumentError('Unknown content hash');
    }
  }
}
