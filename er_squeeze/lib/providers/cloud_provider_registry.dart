import '../models/cloud_account.dart';
import 'cloud_storage_provider.dart';
import 'google_drive_provider.dart';

class CloudProviderRegistry {
  static Future<CloudStorageProvider> connect(CloudAccount account) {
    switch (account.source.provider) {
      case GoogleDriveProvider.providerId:
        return GoogleDriveProvider.connect(account: account);
      default:
        throw const CloudTransferException('Storage provider unavailable');
    }
  }

  static String name(String provider) {
    switch (provider) {
      case GoogleDriveProvider.providerId:
        return 'Google Drive';
      default:
        return 'Cloud storage';
    }
  }
}
