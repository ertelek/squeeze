import 'package:er_squeeze/providers/cloud_storage_provider.dart';
import 'package:er_squeeze/providers/google_drive_provider.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
