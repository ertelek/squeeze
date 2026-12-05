import 'package:er_squeeze/providers/local_storage_provider.dart';
import 'package:er_squeeze/providers/storage_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('source identity includes provider and account', () {
    const first = StorageSourceId(provider: 'drive', account: 'a');
    const same = StorageSourceId(provider: 'drive', account: 'a');
    const second = StorageSourceId(provider: 'drive', account: 'b');
    const other = StorageSourceId(provider: 'dropbox', account: 'a');
    expect(first, same);
    expect(first.hashCode, same.hashCode);
    expect({first, same, second, other, StorageSourceId.phone}, hasLength(4));
    expect(StorageSourceId.fromMap(first.toMap()), first);
  });

  test('local provider rejects another account before accessing MediaStore',
      () async {
    final provider = LocalStorageProvider();
    final video = StorageVideo(
      source: const StorageSourceId(provider: 'drive', account: 'a'),
      id: '123',
      name: 'video.mp4',
      createdAt: DateTime.utc(2026),
    );
    await expectLater(provider.materialize(video), throwsArgumentError);
  });
}
