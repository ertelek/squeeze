import 'dart:io';
import '../models/cloud_account.dart';
import 'storage_provider.dart';

class CloudVideo extends StorageVideo {
  const CloudVideo({
    required super.source,
    required super.id,
    required super.name,
    required super.createdAt,
    required super.originalBytes,
    required super.revision,
    required this.parentId,
    required this.mimeType,
    this.sha256,
    this.md5,
    this.isSqueezed = false,
    this.providerHash,
    this.path,
  });

  final String parentId;
  final String mimeType;
  final String? sha256;
  final String? md5;
  final bool isSqueezed;
  final String? providerHash;
  final String? path;
}

class CloudQuota {
  const CloudQuota({required this.used, this.limit});
  final int used;
  final int? limit;
}

class CloudTransferException implements Exception {
  const CloudTransferException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => message;
}

class CloudCancelled implements Exception {
  const CloudCancelled();
}

typedef IsCancelled = bool Function();

/// Remote content writes use a distinct provider-generated output identity.
/// Originals are never removed by this interface.
abstract interface class CloudStorageProvider {
  CloudAccount get account;
  Future<CloudVideo?> selectedVideo(String id);
  Future<CloudVideo?> video(String id);
  Future<CloudQuota> quota();
  Future<void> download(CloudVideo video, File destination, IsCancelled cancelled);
  Future<String> reserveOutputId({CloudVideo? source, String? outputFolderId});
  Future<void> uploadCopy({
    required CloudVideo source,
    required String outputId,
    required File file,
    required IsCancelled cancelled,
    String? outputFolderId,
  });
  Future<bool> verifyCopy(String id, int bytes, String sha256, File? local);
  void close();
}

class CloudFolderContents {
  const CloudFolderContents(this.folders, this.videos);
  final List<StorageFolder> folders;
  final List<CloudVideo> videos;
}
abstract interface class BrowsableCloudProvider implements CloudStorageProvider {
  StorageFolder get root;
  Future<CloudFolderContents> children(String folderId);
  Future<Uri?> reviewUrl(String id);
}
abstract interface class RevisionReplacementProvider implements CloudStorageProvider {
  Future<void> replace({required CloudVideo source, required File file, required IsCancelled cancelled});
}

abstract interface class VersionedCleanupProvider implements CloudStorageProvider {
  /// Only recoverable removal with a server-enforced version precondition.
  Future<void> trashOriginal(String id, String revision);
}
