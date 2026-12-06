import 'package:flutter_test/flutter_test.dart';
import 'package:er_squeeze/models/cloud_account.dart';
import 'package:er_squeeze/providers/storage_provider.dart';

void main() {
  const account = CloudAccount(
    source: StorageSourceId(provider: 'google-drive', account: 'a'),
    email: 'a@example.com', name: 'A',
  );
  test('old selections default to Wi-Fi only', () {
    final selection = CloudSelection.fromMap({'account': account.toMap(), 'fileIds': ['x']});
    expect(selection.allowMobileData, false);
  });
  test('session network consent and reviewed versions survive restart', () {
    final selection = CloudSelection(account: account, fileIds: ['x', 'x'],
      allowMobileData: true, replaceOriginal: true, selectedVersions: {'x': 'v1'});
    final restored = CloudSelection.fromMap(selection.toMap());
    expect(restored.allowMobileData, true);
    expect(restored.replaceOriginal, true);
    expect(restored.fileIds, ['x']);
    expect(restored.selectedVersions, {'x': 'v1'});
  });
}
