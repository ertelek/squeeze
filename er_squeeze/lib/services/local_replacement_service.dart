import 'dart:io';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import '../models/trash_item.dart';
import '../models/video_job.dart';
import '../providers/storage_provider.dart';
import 'file_integrity.dart';
import 'storage.dart';
import 'video_processor.dart';
import 'video_job_repository.dart';

class LocalReplacementService {
  final StorageService _storage = StorageService();

  /// Publish and verify the replacement before requesting deletion.
  Future<void> clearOldFiles() async {
    final items = await _storage.loadTrashValidated();
      for (final item in items) {
        try {
          await _clearOne(item);
        } catch (e) {
          _toast('Could not finish saving a video. Its recovery record was kept.');
        }
      }
  }

  Future<void> _clearOne(TrashItem item) async {
    final staged = File(item.trashedPath);
    var digest = item.outputSha256;
    final source = item.assetId.isEmpty
        ? null
        : await AssetEntity.fromId(item.assetId);
    final sourceFile = await source?.file;
    if (digest == null) {
      // Existing records without a source digest are recovered as copies.
      if (await staged.length() != item.compressedBytes ||
          item.compressedBytes <= 0) return;
      if (sourceFile != null &&
          !await VideoProcessor().validateOutput(sourceFile, staged)) return;
      digest = await FileIntegrity.digest(staged);
    }
    var replacement = item.replacementAssetId == null
        ? null
        : await AssetEntity.fromId(item.replacementAssetId!);
    if (replacement == null) {
      if (!await FileIntegrity.matches(staged, item.compressedBytes, digest)) return;
      replacement = await PhotoManager.editor.saveVideo(
        staged,
        title: p.basename(item.originalPath),
        relativePath: Platform.isAndroid ? source?.relativePath : null,
      );
      if (replacement == null || replacement.id == item.assetId) return;
      item = item.withReplacement(replacement.id, digest);
      await _storage.updateTrashItem(item);
    }
    if (replacement.id == item.assetId) return;
    final savedFile = await replacement.file;
    if (savedFile == null ||
        !await FileIntegrity.matches(savedFile, item.compressedBytes, digest)) {
      return;
    }

    var originalRemoved = false;
    if (source != null) {
      final current = await AssetEntity.fromId(item.assetId);
      final currentFile = await current?.file;
      final sameAlbum = Platform.isAndroid &&
          current?.relativePath != null &&
          current?.relativePath == replacement.relativePath;
      final currentDigest = currentFile == null
          ? null
          : await FileIntegrity.digest(currentFile);
      if (FileIntegrity.canRemoveOriginal(
        expectedSource: item.sourceSha256,
        currentSource: currentDigest,
        replacementVerified: true,
        sameAlbum: sameAlbum,
      )) {
        final deleted = await PhotoManager.editor.deleteWithIds([item.assetId]);
        if (!deleted.contains(item.assetId)) return;
        originalRemoved = true;
      } else {
        _toast('Compressed copy saved. The original was kept for safety.');
      }
    }
    if (item.sourceSha256 != null && item.assetId.isNotEmpty) {
      final repository = await VideoJobRepository.open();
      final key = VideoJobKey(
        source: StorageSourceId.phone,
        videoId: item.assetId,
        revision: item.sourceSha256!,
      );
      final record = await repository.find(key);
      if (record != null) {
        await repository.saveCheckpoint(record.checkpoint(
          VideoJobStage.completed,
          compressedBytes: item.compressedBytes,
          remoteOutputId: replacement.id,
          outputSha256: digest,
          originalRemoved: originalRemoved,
        ));
      }
    }
    await _storage.removeTrashItem(item);
    await VideoProcessor().discardTemp(staged);
  }

  void _toast(String message) {
    Fluttertoast.showToast(msg: message, toastLength: Toast.LENGTH_LONG);
  }
}
