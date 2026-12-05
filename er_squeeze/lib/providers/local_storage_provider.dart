import 'dart:io';

import 'package:photo_manager/photo_manager.dart';

import 'storage_provider.dart';

/// Adapts the existing MediaStore/PhotoManager read path.
class LocalStorageProvider implements StorageProvider {
  final Map<String, AssetPathEntity> _albums = {};

  @override
  StorageSourceId get source => StorageSourceId.phone;

  @override
  Future<List<StorageFolder>> listFolders() async {
    final paths = await PhotoManager.getAssetPathList(type: RequestType.video);
    _albums
      ..clear()
      ..addEntries(paths.map((path) => MapEntry(path.id, path)));
    return [
      for (final path in paths) StorageFolder(id: path.id, name: path.name),
    ];
  }

  @override
  Stream<StorageVideo> listVideos(String folderId) async* {
    final album = _albums[folderId];
    if (album == null) {
      throw StateError('Album unavailable: $folderId');
    }
    final total = await album.assetCountAsync;
    const pageSize = 50;
    for (var start = 0; start < total; start += pageSize) {
      final end = start + pageSize > total ? total : start + pageSize;
      final assets = await album.getAssetListRange(start: start, end: end);
      for (final asset in assets) {
        if (asset.type != AssetType.video) continue;
        var size = 0;
        try {
          final file = await asset.file;
          if (file != null) size = await file.length();
        } catch (_) {
          // Preserve existing unknown-size behaviour.
        }
        yield _reference(asset, originalBytes: size);
      }
    }
  }

  @override
  Future<StorageVideo?> getVideo(String id) async {
    final asset = await AssetEntity.fromId(id);
    if (asset == null || asset.type != AssetType.video) return null;
    return _reference(asset);
  }

  @override
  Future<File?> materialize(StorageVideo video) async {
    if (video.source != source) {
      throw ArgumentError('Video belongs to a different storage source');
    }
    final asset = await AssetEntity.fromId(video.id);
    if (asset == null || asset.type != AssetType.video) return null;
    return asset.file;
  }

  StorageVideo _reference(AssetEntity asset, {int originalBytes = 0}) =>
      StorageVideo(
        source: source,
        id: asset.id,
        name: asset.title ?? 'Video',
        createdAt: asset.createDateTime,
        originalBytes: originalBytes,
      );
}
