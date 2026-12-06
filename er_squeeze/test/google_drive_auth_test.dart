import 'package:er_squeeze/services/google_drive_auth.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('er_squeeze/google_drive_auth');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('video picker returns unique explicit IDs for the requested account', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pick');
      expect(call.arguments, {'email': 'test@example.com', 'folder': false});
      return {'token': 'token', 'ids': ['a', 'b', 'a', '']};
    });
    final result = await GoogleDriveAuth().pick('test@example.com');
    expect(result?.ids, ['a', 'b']);
  });

  test('folder picker is a separate explicit request', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments, {'email': 'test@example.com', 'folder': true});
      return {'token': 'token', 'ids': ['folder']};
    });
    expect((await GoogleDriveAuth().pick('test@example.com', folder: true))?.ids, ['folder']);
  });

  test('cancelling picker returns no selection', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'cancelled');
    });
    expect(await GoogleDriveAuth().pick('test@example.com'), isNull);
  });

  test('empty selection does not authorize a job', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => {'token': 'token', 'ids': []});
    expect(await GoogleDriveAuth().pick('test@example.com'), isNull);
  });

  test('IDs without an access token are rejected', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => {'ids': ['a']});
    await expectLater(GoogleDriveAuth().pick('test@example.com'),
        throwsA(isA<CloudAuthorizationRequired>()));
  });
}
