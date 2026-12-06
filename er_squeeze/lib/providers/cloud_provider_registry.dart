import '../models/cloud_account.dart';
import 'cloud_storage_provider.dart';
import 'google_drive_provider.dart';
import 'dropbox_provider.dart';
import 'onedrive_provider.dart';
import '../services/cloud_oauth.dart';
import '../services/google_drive_auth.dart';

class CloudProviderRegistry {
  static Future<CloudStorageProvider> connect(CloudAccount account) =>
      authorize(account.source.provider, account: account);

  static Future<CloudStorageProvider> authorize(String provider,
      {CloudAccount? account, bool interactive = false}) {
    switch (provider) {
      case GoogleDriveProvider.providerId:
        return GoogleDriveProvider.connect(account: account, interactive: interactive);
      case DropboxProvider.providerId:
        return DropboxProvider.connect(account: account, interactive: interactive);
      case OneDriveProvider.providerId:
        return OneDriveProvider.connect(account: account, interactive: interactive);
      default:
        throw const CloudTransferException('Storage provider unavailable');
    }
  }

  static bool configured(String provider) {
    switch (provider) {
      case GoogleDriveProvider.providerId: return true;
      case DropboxProvider.providerId: return CloudOAuthConfig.dropbox.configured;
      case OneDriveProvider.providerId: return CloudOAuthConfig.oneDrive.configured;
      default: return false;
    }
  }

  static Future<void> disconnect(CloudAccount account) async {
    if (account.source.provider == GoogleDriveProvider.providerId) {
      await GoogleDriveAuth().revoke(account.email);
    } else {
      await CloudOAuth.forget(account);
    }
  }

  static String name(String provider) {
    switch (provider) {
      case GoogleDriveProvider.providerId:
        return 'Google Drive';
      case DropboxProvider.providerId: return 'Dropbox';
      case OneDriveProvider.providerId: return 'OneDrive';
      default:
        return 'Cloud storage';
    }
  }
}
