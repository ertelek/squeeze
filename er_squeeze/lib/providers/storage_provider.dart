import 'dart:io';

/// Account IDs are stable provider-issued IDs, not emails or access tokens.
class StorageSourceId {
  const StorageSourceId({required this.provider, required this.account});

  static const phone = StorageSourceId(provider: 'local', account: 'device');

  final String provider;
  final String account;

  Map<String, dynamic> toMap() => {'provider': provider, 'account': account};

  factory StorageSourceId.fromMap(Map<String, dynamic> map) => StorageSourceId(
        provider: map['provider'] as String,
        account: map['account'] as String,
      );

  @override
  bool operator ==(Object other) =>
      other is StorageSourceId &&
      other.provider == provider &&
      other.account == account;

  @override
  int get hashCode => Object.hash(provider, account);
}

class StorageFolder {
  const StorageFolder({required this.id, required this.name});

  final String id;
  final String name;
}

class StorageVideo {
  const StorageVideo({
    required this.source,
    required this.id,
    required this.name,
    required this.createdAt,
    this.originalBytes = 0,
    this.revision,
  });

  final StorageSourceId source;
  final String id;
  final String name;
  final DateTime createdAt;
  final int originalBytes;

  /// Opaque provider version; never infer equality from a filename or size.
  final String? revision;
}

/// Read-side boundary for the existing file-based encoder. Write operations
/// will be introduced with a safe commit protocol, not delete-then-upload.
abstract interface class StorageProvider {
  StorageSourceId get source;

  Future<List<StorageFolder>> listFolders();
  Stream<StorageVideo> listVideos(String folderId);
  Future<StorageVideo?> getVideo(String id);

  /// Returns a readable local file, or null if unavailable. The caller must
  /// not delete this file: local providers can return the user's original.
  Future<File?> materialize(StorageVideo video);
}
