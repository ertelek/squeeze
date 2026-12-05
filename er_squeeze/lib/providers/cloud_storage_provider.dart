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
  });

  final String parentId;
  final String mimeType;
  final String? sha256;
  final String? md5;
  final bool isSqueezed;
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
  Future<List<StorageFolder>> childFolders(String parentId);
  Stream<CloudVideo> videosInFolder(String folderId);
  Future<CloudVideo?> video(String id);
  Future<CloudQuota> quota();
  Future<void> download(CloudVideo video, File destination, IsCancelled cancelled);
  Future<String> reserveOutputId();
  Future<void> uploadCopy({
    required CloudVideo source,
    required String outputId,
    required File file,
    required IsCancelled cancelled,
  });
  Future<bool> verifyCopy(String id, int bytes, String sha256, File? local);
  void close();
}
