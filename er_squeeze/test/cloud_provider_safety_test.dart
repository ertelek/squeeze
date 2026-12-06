import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:er_squeeze/providers/cloud_hashes.dart';
import 'package:er_squeeze/providers/cloud_http.dart';
import 'package:er_squeeze/providers/dropbox_provider.dart';

void main() {
  test('Dropbox replacement requires matching revision without autorename', () {
    final args = DropboxProvider.commitArgs('/test.mp4', 'abc123456');
    expect(args['mode'], {'.tag':'update', 'update':'abc123456'});
    expect(args['strict_conflict'], true);
    expect(args['autorename'], false);
    expect(DropboxProvider.commitArgs('/copy.mp4', null)['mode'], 'add');
  });
  test('Dropbox content hash uses SHA256 of block hashes', () async {
    final folder = await Directory.systemTemp.createTemp('cloud_hash_test');
    addTearDown(() => folder.delete(recursive: true));
    final file = File(folder.path + '/test');
    await file.writeAsBytes(utf8.encode('abc'));
    expect(await CloudHashes.dropbox(file),
      sha256.convert(sha256.convert(utf8.encode('abc')).bytes).toString());
  });
  test('QuickXor hash zero input and a single byte', () async {
    final folder = await Directory.systemTemp.createTemp('quickxor_test');
    addTearDown(() => folder.delete(recursive: true));
    final file = File(folder.path + '/test');
    await file.writeAsBytes([]);
    expect(await CloudHashes.quickXor(file), base64Encode(List.filled(20,0)));
    await file.writeAsBytes([65]);
    final expected = List<int>.filled(20,0);
    expected[0] = 65;
    expected[12] = 1;
    expect(await CloudHashes.quickXor(file), base64Encode(expected));
  });
  test('only HTTPS endpoints without user info are permitted', () {
    expect(CloudHttp.safeHttps(Uri.parse('https://graph.microsoft.com/v1.0/me')), true);
    expect(CloudHttp.safeHttps(Uri.parse('http://graph.microsoft.com')), false);
    expect(CloudHttp.safeHttps(Uri.parse('https://user@graph.microsoft.com')), false);
    expect(CloudHttp.safeHttps(Uri.parse('https://graph.microsoft.com:8443')), false);
  });
}
