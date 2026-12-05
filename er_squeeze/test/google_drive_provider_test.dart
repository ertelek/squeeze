import 'dart:convert';
import 'dart:io';
import 'package:er_squeeze/models/cloud_account.dart';
import 'package:er_squeeze/providers/storage_provider.dart';
import 'package:er_squeeze/providers/cloud_storage_provider.dart';
import 'package:er_squeeze/providers/google_drive_provider.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeTransport extends DriveTransport {
  FakeTransport(this.replies) : super('test-token');
  final List<DriveResponse> replies;
  final List<Uri> urls = [];
  final List<String> methods = [];
  final List<List<int>?> bodies = [];

  @override
  Future<DriveResponse> request(String method, Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    bool retryAuth = true,
  }) async {
    urls.add(uri);
    methods.add(method);
    bodies.add(body);
    if (replies.isEmpty) throw StateError('Unexpected request');
    return replies.removeAt(0);
  }
}

DriveResponse ok(Map<String, dynamic> body) =>
    DriveResponse(200, const {}, jsonEncode(body));

const account = CloudAccount(
  source: StorageSourceId(provider: 'google-drive', account: 'account-a'),
  email: 'test@example.com',
  name: 'Test',
);

void main() {
  test('only HTTPS Google API upload endpoints are trusted', () {
    expect(DriveTransport.trusted(Uri.parse('https://www.googleapis.com/upload/drive/v3/files')), isTrue);
    expect(DriveTransport.trusted(Uri.parse('http://www.googleapis.com/upload')), isFalse);
    expect(DriveTransport.trusted(Uri.parse('https://www.googleapis.com.example.org/upload')), isFalse);
    expect(DriveTransport.trusted(Uri.parse('https://www.googleapis.com:444/upload')), isFalse);
  });

  test('resumable upload acknowledgements are bounded', () {
    expect(GoogleDriveProvider.acknowledgedBytes(null, 100), 0);
    expect(GoogleDriveProvider.acknowledgedBytes('bytes=0-49', 100), 50);
    expect(() => GoogleDriveProvider.acknowledgedBytes('bytes=0-100', 100), throwsA(isA<CloudTransferException>()));
    expect(() => GoogleDriveProvider.acknowledgedBytes('bytes=5-10', 100), throwsA(isA<CloudTransferException>()));
  });

  test('copy names retain the original extension', () {
    expect(GoogleDriveProvider.copyName('Holiday.mp4'), 'Holiday_squeezed.mp4');
  });

  test('selected video loads only its exact file metadata', () async {
    final transport = FakeTransport([
      ok({'id': 'selected', 'name': 'First.mp4', 'mimeType': 'video/mp4',
        'version': '1', 'size': '100', 'parents': ['folder'],
        'ownedByMe': true, 'sha256Checksum': 'digest', 'capabilities': {'canDownload': true}}),
      ok({'id': 'other', 'name': 'Other.mp4', 'mimeType': 'video/mp4',
        'version': '1', 'size': '100', 'parents': ['folder'],
        'ownedByMe': false, 'capabilities': {'canDownload': true}}),
    ]);
    addTearDown(transport.close);
    final provider = GoogleDriveProvider(account, transport);
    expect((await provider.selectedVideo('selected'))?.id, 'selected');
    expect(await provider.selectedVideo('other'), isNull);
    expect(transport.urls.map((uri) => uri.path), ['/drive/v3/files/selected', '/drive/v3/files/other']);
  });

  test('selection deduplicates IDs and legacy folders authorize no files', () {
    final selection = CloudSelection(account: account, fileIds: ['a', 'b', 'a', '']);
    expect(CloudSelection.fromMap(selection.toMap()).fileIds, ['a', 'b']);
    expect(CloudSelection.fromMap({
      'account': account.toMap(),
      'folder': {'id': 'old', 'name': 'Old folder'},
    }).fileIds, isEmpty);
  });

  test('changed source prevents starting an upload', () async {
    final transport = FakeTransport([
      ok({'id': 'source', 'name': 'Video.mp4', 'mimeType': 'video/mp4',
        'version': '2', 'size': '100', 'parents': ['folder']}),
    ]);
    addTearDown(transport.close);
    final provider = GoogleDriveProvider(account, transport);
    final directory = await Directory.systemTemp.createTemp('drive_test');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video.mp4');
    await file.writeAsBytes([1, 2, 3]);
    final source = CloudVideo(
      source: account.source, id: 'source', name: 'Video.mp4',
      createdAt: DateTime.utc(2026), originalBytes: 100, revision: '1',
      parentId: 'folder', mimeType: 'video/mp4',
    );
    await expectLater(provider.uploadCopy(source: source, outputId: 'copy',
      file: file, cancelled: () => false), throwsA(isA<CloudTransferException>()));
    expect(transport.methods, ['GET']);
  });

  for (final destination in <String?>[null, 'picked-folder']) {
    test('upload uses only the explicitly selected destination: $destination', () async {
      final transport = FakeTransport([
        ok({'id': 'source', 'name': 'Video.mp4', 'mimeType': 'video/mp4',
          'version': '1', 'size': '100', 'parents': ['unshared-parent']}),
        if (destination != null)
          ok({'id': destination, 'mimeType': 'application/vnd.google-apps.folder',
            'ownedByMe': true, 'capabilities': {'canAddChildren': true}}),
        const DriveResponse(200, {'location': 'https://www.googleapis.com/upload/drive/v3/files?upload_id=test'}, ''),
        ok({'id': 'copy'}),
      ]);
      addTearDown(transport.close);
      final provider = GoogleDriveProvider(account, transport);
      final directory = await Directory.systemTemp.createTemp('drive_destination');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/video.mp4');
      await file.writeAsBytes([1, 2, 3]);
      final source = CloudVideo(
        source: account.source, id: 'source', name: 'Video.mp4',
        createdAt: DateTime.utc(2026), originalBytes: 100, revision: '1',
        parentId: 'unshared-parent', mimeType: 'video/mp4',
      );
      await provider.uploadCopy(source: source, outputId: 'copy', file: file,
        cancelled: () => false, outputFolderId: destination);
      final metadata = jsonDecode(utf8.decode(transport.bodies[destination == null ? 1 : 2]!)) as Map;
      expect(metadata['parents'], destination == null ? null : [destination]);
      expect(metadata['id'], 'copy');
      expect(transport.methods, ['GET', if (destination != null) 'GET', 'POST', 'PUT']);
    });
  }

  test('full quota returns an actionable error without deleting originals', () async {
    final transport = FakeTransport([
      ok({'id': 'source', 'name': 'Video.mp4', 'mimeType': 'video/mp4',
        'version': '1', 'size': '100', 'parents': ['folder']}),
      DriveResponse(403, const {}, jsonEncode({'error': {'errors': [
        {'reason': 'storageQuotaExceeded'},
      ]}})),
    ]);
    addTearDown(transport.close);
    final provider = GoogleDriveProvider(account, transport);
    final directory = await Directory.systemTemp.createTemp('drive_quota');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video.mp4');
    await file.writeAsBytes([1, 2, 3]);
    final source = CloudVideo(source: account.source, id: 'source',
      name: 'Video.mp4', createdAt: DateTime.utc(2026), originalBytes: 100,
      revision: '1', parentId: 'folder', mimeType: 'video/mp4');
    await expectLater(provider.uploadCopy(source: source, outputId: 'copy',
      file: file, cancelled: () => false),
      throwsA(isA<CloudTransferException>().having((e) => e.message, 'message', contains('Google storage is full'))));
    expect(transport.methods, ['GET', 'POST']);
  });

  test('missing quota usage does not imply zero usage', () async {
    final transport = FakeTransport([ok({'storageQuota': {'limit': '100'}})]);
    addTearDown(transport.close);
    await expectLater(GoogleDriveProvider(account, transport).quota(),
      throwsA(isA<CloudTransferException>()));
  });

  test('verification rejects a wrong checksum or missing output marker', () async {
    final transport = FakeTransport([
      ok({'id': 'copy', 'size': '3', 'sha256Checksum': 'wrong',
        'appProperties': {'squeezeOutput': 'true'}}),
      ok({'id': 'copy', 'size': '3', 'sha256Checksum': 'right'}),
      ok({'id': 'copy', 'size': '3', 'sha256Checksum': 'right',
        'appProperties': {'squeezeOutput': 'true'}}),
    ]);
    addTearDown(transport.close);
    final provider = GoogleDriveProvider(account, transport);
    expect(await provider.verifyCopy('copy', 3, 'right', null), isFalse);
    expect(await provider.verifyCopy('copy', 3, 'right', null), isFalse);
    expect(await provider.verifyCopy('copy', 3, 'right', null), isTrue);
  });

}
