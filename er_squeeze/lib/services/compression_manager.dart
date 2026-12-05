import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:flutter/services.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models/folder_job.dart';
import '../models/job_status.dart';
import '../models/trash_item.dart';
import '../providers/local_storage_provider.dart';
import '../providers/storage_provider.dart';
import '../services/foreground_notifier.dart';
import '../services/storage.dart';
import '../services/video_processor.dart';
import 'storage_space_helper.dart';
import 'file_integrity.dart';
import 'resource_guard.dart';

/// Coordinates scanning video albums via MediaStore (photo_manager),
/// re-encoding videos, progress accounting, and foreground notifications.
class CompressionManager {
  static final CompressionManager _instance = CompressionManager._();
  CompressionManager._();
  factory CompressionManager() => _instance;

  final StorageService _storage = StorageService();
  final StorageProvider _provider = LocalStorageProvider();
  final ResourceGuard _resourceGuard = ResourceGuard();
  final DeviceResourceMonitor _resourceMonitor = DeviceResourceMonitor();
  String? _waitingReason;

  // ✅ MediaScanner channel (Android only)
  static const MethodChannel _mediaScannerChannel =
      MethodChannel('er_squeeze/media_scanner');

  bool _isRunningFlag = false;
  bool _isPausedFlag = false;
  bool _cancelRequested = false;
  bool _clearingOldFiles = false;
  int? _activeFfmpegSessionId;
  Completer<void>? _stopBarrier;

  // ✅ Track current encode so pause/stop can clean up correctly.
  File? _activeTempFile;
  String? _activeAssetId; // informational + debugging (and future use)

  bool get isRunning => _stopBarrier != null;
  bool get isPaused => _isPausedFlag;
  String? get waitingReason => _waitingReason;

  void restorePaused() {
    if (_stopBarrier == null) _isPausedFlag = true;
  }

  bool _isLastAssetInJob(FolderJob job, String assetId) {
    for (final entry in job.fileIndex.entries) {
      if (!entry.value.compressed && entry.key != assetId) {
        return false;
      }
    }
    return true;
  }

  Future<void> start() async {
    if (_stopBarrier != null) return;

    _isRunningFlag = true;
    _isPausedFlag = false;
    _stopBarrier = Completer<void>();
    _log('Compression START');
    _cancelRequested = false;
    try {
      await _run();
    } catch (e) {
      _log('Compression stopped: $e');
      _toast('Compression was interrupted. Open Squeeze to try again.');
    } finally {
      await _finish();
    }
  }

  Future<void> _run() async {
    await _storage.saveOptions(manualPause: false);
    await ForegroundNotifier.init();
    if (Platform.isAndroid) {
      await Permission.notification.request();
    }

    await ForegroundNotifier.start(
      title: 'Setting things up',
      text: 'Preparing to squeeze…',
    );

    // Ensure media permission (MediaStore / Photos).
    final ps = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        iosAccessLevel: IosAccessLevel.readWrite,
        androidPermission: AndroidPermission(
          type: RequestType.video,
          mediaLocation: false,
        ),
      ),
    );

    // ✅ If LIMITED access, do not start.
    if (ps == PermissionState.limited) {
      _toast(
        'Please grant full media access in Settings to start compression.',
      );
      return;
    }

    if (!(ps.isAuth || ps.hasAccess)) {
      _toast('Permission to access videos was denied.');
      return;
    }

    final jobs = await _storage.loadJobs();
    final options = await _storage.loadOptions();
    final suffix = (options['suffix'] ?? '_compressed').toString();
    final keepOriginal = (options['keepOriginal'] ?? false) as bool;

    final folders = await _provider.listFolders();
    final folderIds = folders.map((folder) => folder.id).toSet();

    final videoProcessor = VideoProcessor();

    for (final entry in jobs.entries) {
      if (!_isRunningFlag) break;

      final job = entry.value;
      if (job.status == JobStatus.completed) continue;

      if (!folderIds.contains(job.folderPath)) {
        _log('Album missing for job ${job.displayName} (${job.folderPath})');
        job.status = JobStatus.completed;
        await _storage.saveJobs(jobs);
        continue;
      }

      job.status = JobStatus.inProgress;
      await ForegroundNotifier.update(
        title: 'Squeezing ${job.displayName}',
        text: keepOriginal ? '' : _buildNotificationText(job),
      );
      await _storage.saveJobs(jobs);

      _log('Working on album: ${job.displayName} (id=${job.folderPath})');

      // Index assets for this album (oldest → newest).
      await _indexAssetsForJob(job);
      await _storage.saveJobs(jobs);

      await ForegroundNotifier.update(
        title: 'Squeezing ${_composeDisplayTitle(job)}',
        text: keepOriginal ? '' : _buildNotificationText(job),
      );

      // Main processing loop
      while (_isRunningFlag) {
        if (_isPausedFlag) {
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }

        final asset = await _findNextAssetForJob(job);
        if (asset == null) {
          job.status = JobStatus.completed;
          await _storage.saveJobs(jobs);
          _log('Album completed: ${job.displayName}');
          break;
        }

        job.currentFilePath = asset.name;
        await _storage.saveJobs(jobs);
        await ForegroundNotifier.update(
          title: 'Squeezing ${_composeDisplayTitle(job)}',
          text: keepOriginal ? '' : _buildNotificationText(job),
        );

        // ✅ storage warning
        await _checkStorageAndWarnIfLow(jobs);

        final file = await _provider.materialize(asset);
        if (file == null) {
          _log('Asset file is null for id=${asset.id}, skipping.');
          _markAssetDone(job, asset.id, 0);
          await _storage.saveJobs(jobs);
          continue;
        }

        // ✅ Skip if already tagged as Squeeze output
        final alreadyTagged =
            await videoProcessor.isAlreadyCompressedBySqueeze(file);
        if (alreadyTagged) {
          final originalSize = await videoProcessor.safeLength(file);
          _markAssetDone(job, asset.id, originalSize);
          await _storage.saveJobs(jobs);
          continue;
        }

        final pending = await _storage.loadTrashValidated();
        if (pending.any((item) => item.assetId == asset.id)) {
          _markAssetDone(job, asset.id, await videoProcessor.safeLength(file));
          await _storage.saveJobs(jobs);
          continue;
        }
        if (!_isRunningFlag || _isPausedFlag) continue;
        final inputBytes = await videoProcessor.safeLength(file);
        if (!await _waitForResources(inputBytes)) continue;
        final sourceDigest = await FileIntegrity.digest(file);
        if (!_isRunningFlag || _isPausedFlag) continue;
        _cancelRequested = false;

        // Encode into private storage, preserving container/extension.
        final handle = await videoProcessor.encodeToTempSameContainer(
          file,
          targetCrf: 23,
        );

        // ✅ Track active session + temp file so pause can clean it up.
        _activeFfmpegSessionId = await handle.session.getSessionId();
        _activeTempFile = handle.tempFile;
        _activeAssetId = asset.id;

        // Only the owning loop removes output, after FFmpeg has stopped.
        var cancellationSent = false;
        final monitorClock = Stopwatch()..start();
        while (true) {
          if (monitorClock.elapsed >= const Duration(seconds: 5)) {
            monitorClock.reset();
            final sample = await _resourceMonitor.sample();
            final reason = _resourceGuard.observe(sample, encoding: true);
            if (reason != null) {
              _waitingReason = reason;
              _cancelRequested = true;
              await ForegroundNotifier.update(text: reason);
            }
          }
          if ((!_isRunningFlag || _isPausedFlag || _cancelRequested) &&
              !cancellationSent) {
            _cancelRequested = true;
            final id = _activeFfmpegSessionId;
            if (id != null) {
              await FFmpegKit.cancel(id);
              cancellationSent = true;
            }
          }
          if (await handle.session.getReturnCode() != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }

        final rc = await handle.session.getReturnCode();

        // ✅ If we paused/stopped (or got a cancel return code), cleanup and DO NOT
        // mark the asset completed.
        final bool interrupted =
            !_isRunningFlag || _isPausedFlag || _cancelRequested ||
            (rc != null && rc.isValueCancel());

        if (interrupted) {
          // Best-effort: delete partial temp output so pause doesn't leak storage.
          await videoProcessor.discardTemp(handle.tempFile);

          // Clear active tracking
          _activeFfmpegSessionId = null;
          _activeTempFile = null;
          _activeAssetId = null;

          // If stop was requested, break out.
          if (!_isRunningFlag) break;

          // If paused, loop will idle at top until resume.
          continue;
        }

        // ✅ Success path
        if (rc != null && rc.isValueSuccess()) {
          final originalSize = await videoProcessor.safeLength(file);
          final compressedSize = await videoProcessor.safeLength(handle.tempFile);

          // ✅ If output is not smaller: discard and keep original
          final smaller =
              await videoProcessor.validateOutput(file, handle.tempFile) &&
              await FileIntegrity.matches(file, originalSize, sourceDigest);
          if (!smaller) {
            await videoProcessor.discardTemp(handle.tempFile);
            _markAssetDone(job, asset.id, originalSize);
            await _storage.saveJobs(jobs);

            _activeFfmpegSessionId = null;
            _activeTempFile = null;
            _activeAssetId = null;
            continue;
          }

          if (!_isRunningFlag || _isPausedFlag || _cancelRequested) {
            await videoProcessor.discardTemp(handle.tempFile);
            _activeFfmpegSessionId = null;
            _activeTempFile = null;
            _activeAssetId = null;
            continue;
          }
          if (!keepOriginal) {
            // In-place semantics: defer delete+replace until user clears old files.
            final item = TrashItem(
              originalPath: file.path,
              trashedPath: handle.tempFile.path,
              bytes: originalSize,
              compressedBytes: compressedSize,
              originalExt: handle.ext,
              trashedAt: DateTime.now(),
              assetId: asset.id,
              sourceSha256: sourceDigest,
              outputSha256: await FileIntegrity.digest(handle.tempFile),
            );
            await _storage.addTrashItem(item);
            job.compressedPaths.add(handle.tempFile.path);
          } else {
            // Keep-original semantics: create a separate output next to the source.
            final srcExt = handle.ext;
            final stem = p.basenameWithoutExtension(file.path);
            final safeSuffix =
                suffix.trim().isEmpty ? '_compressed' : suffix.trim();
            final outPath = p.join(file.parent.path, '$stem$safeSuffix$srcExt');

            // Avoid collisions
            var finalOut = outPath;
            int counter = 1;
            while (await File(finalOut).exists()) {
              finalOut =
                  p.join(file.parent.path, '$stem$safeSuffix-$counter$srcExt');
              counter++;
            }

            await handle.tempFile.copy(finalOut);
            await videoProcessor.discardTemp(handle.tempFile);

            // ✅ Make Gallery see it (best-effort)
            await _scanFileIfAndroid(finalOut);

            job.compressedPaths.add(finalOut);
          }

          _markAssetDone(job, asset.id, originalSize);
          await _storage.saveJobs(jobs);

          await ForegroundNotifier.update(
            title: 'Squeezing ${_composeDisplayTitle(job)}',
            text: keepOriginal ? '' : _buildNotificationText(job),
          );

          // Clear active tracking
          _activeFfmpegSessionId = null;
          _activeTempFile = null;
          _activeAssetId = null;

          final isLast = _isLastAssetInJob(job, asset.id);
          if (!isLast) {
            for (int i = 0; i < 60; i++) {
              if (!_isRunningFlag || _isPausedFlag) break;
              await Future<void>.delayed(const Duration(seconds: 1));
            }
          }
        } else {
          // Error (non-cancel): record logs and mark asset to avoid infinite loop.
          try {
            final allLogs = await handle.session.getAllLogs();
            final output = allLogs.map((e) => e.getMessage()).join('\n');
            job.errorMessage = output;
          } catch (e) {
            job.errorMessage = e.toString();
          }

          await videoProcessor.discardTemp(handle.tempFile);

          // Mark done so we don't spin forever on a bad asset.
          _markAssetDone(job, asset.id, 0);
          await _storage.saveJobs(jobs);

          // Clear active tracking
          _activeFfmpegSessionId = null;
          _activeTempFile = null;
          _activeAssetId = null;

          if (_isPausedFlag) {
            while (_isPausedFlag && _isRunningFlag) {
              await Future<void>.delayed(const Duration(milliseconds: 300));
            }
          } else if (!_isRunningFlag) {
            break;
          }
        }
      }
    }

  }

  void _markAssetDone(FolderJob job, String id, int originalSize) {
    job.completedSizes[id] = originalSize;
    final prev = job.fileIndex[id];
    job.fileIndex[id] = FileState(
      originalBytes: prev?.originalBytes ?? originalSize,
      compressed: true,
    );
    job.totalBytes = job.mappedTotalBytes;
    job.processedBytes = job.mappedCompressedBytes;
  }

  Future<bool> _waitForResources(int inputBytes) async {
    while (_isRunningFlag && !_isPausedFlag) {
      final sample = await _resourceMonitor.sample();
      final reason = _resourceGuard.observe(sample, encoding: false);
      final storageOkay = ResourceGuard.hasStagingSpace(sample, inputBytes);
      _waitingReason = !storageOkay
          ? 'Waiting for enough free storage'
          : reason;
      if (_waitingReason == null && !_resourceGuard.needsIdleConfirmation) {
        return _isRunningFlag && !_isPausedFlag;
      }
      if (_waitingReason != null) {
        await ForegroundNotifier.update(text: _waitingReason!);
      }
      await Future<void>.delayed(const Duration(seconds: 5));
    }
    return false;
  }

  Future<void> pause() async {
    if (!_isRunningFlag) return;
    _isPausedFlag = true;
    _cancelRequested = true;
    await _storage.saveOptions(manualPause: true);
    await ForegroundNotifier.update(text: 'Paused');
  }

  Future<void> resume() async {
    await _storage.saveOptions(manualPause: false);
    _isPausedFlag = false;
    if (_stopBarrier == null) {
      unawaited(start());
      return;
    }
    await ForegroundNotifier.update(text: 'Resumed');
  }

  Future<void> stopAndWait({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    _isRunningFlag = false;
    _isPausedFlag = false;
    _cancelRequested = true;
    final future = _stopBarrier?.future;
    if (future != null) await future.timeout(timeout);
    await _storage.saveOptions(manualPause: false);
  }

  Future<void> stop() => stopAndWait();

  /// Publish and verify the replacement before requesting deletion.
  Future<void> clearOldFiles() async {
    if (_clearingOldFiles) return;
    _clearingOldFiles = true;
    try {
      final items = await _storage.loadTrashValidated();
      for (final item in items) {
        try {
          await _clearOne(item);
        } catch (e) {
          _log('Could not finalize replacement: $e');
          _toast('Could not finish saving a video. Its recovery record was kept.');
        }
      }
    } finally {
      _clearingOldFiles = false;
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
      item = item.withReplacement(replacement.id);
      await _storage.updateTrashItem(item);
    }
    final savedFile = await replacement.file;
    if (savedFile == null ||
        !await FileIntegrity.matches(savedFile, item.compressedBytes, digest)) {
      return;
    }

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
      } else {
        _toast('Compressed copy saved. The original was kept for safety.');
      }
    }
    await _storage.removeTrashItem(item);
    await VideoProcessor().discardTemp(staged);
  }

  Future<void> _scanFileIfAndroid(String path) async {
    if (!Platform.isAndroid) return;
    try {
      await _mediaScannerChannel.invokeMethod<void>('scanFile', {'path': path});
    } catch (e) {
      // Non-fatal: file exists; gallery may update later.
      _log('Media scan failed for $path: $e');
    }
  }

  void _log(String message) {
    // print(message);
  }

  void _toast(String msg) {
    Fluttertoast.showToast(msg: msg, toastLength: Toast.LENGTH_LONG);
  }

  String _composeDisplayTitle(FolderJob job) => job.displayName;

  String _buildNotificationText(FolderJob job) {
    final completedFileCount =
        job.fileIndex.values.where((a) => a.compressed).length;
    final totalFileCount = job.fileIndex.length;
    return 'Completed: $completedFileCount / $totalFileCount (${_formatPercent(completedFileCount, totalFileCount)})';
  }

  String _formatPercent(int done, int total) {
    if (total <= 0) return '0%';
    final pct = (done / total * 100).clamp(0, 100);
    return '${pct.toStringAsFixed(1)}%';
  }

  int _bytesLeftAcrossJobs(Map<String, FolderJob> jobs) {
    var sum = 0;
    for (final job in jobs.values) {
      for (final entry in job.fileIndex.entries) {
        if (!entry.value.compressed) {
          sum += entry.value.originalBytes;
        }
      }
    }
    return sum;
  }

  Future<void> _checkStorageAndWarnIfLow(Map<String, FolderJob> jobs) async {
    if (!Platform.isAndroid) return;

    final freeBytes = await StorageSpaceHelper.getFreeBytes();
    final bytesLeft = _bytesLeftAcrossJobs(jobs);

    // ✅ Use validated trash: if temps are gone, don’t warn about “clear old files”.
    final hasPendingOldFiles = (await _storage.loadTrashValidated()).isNotEmpty;

    if (freeBytes <= 0 || bytesLeft <= 0 || !hasPendingOldFiles) return;

    if (freeBytes < bytesLeft * 2) {
      _toast('Storage is getting low. Open Squeeze and clear old files.');
      await ForegroundNotifier.update(
        text: 'Low storage: open Squeeze and clear old files',
      );

      final ratio = (bytesLeft * 2) / freeBytes;
      final seconds = (ratio * 5).clamp(3, 30).toInt();
      for (int i = 0; i < seconds; i++) {
        if (!_isRunningFlag || _isPausedFlag) break;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<void> _finish() async {
    try {
      // ✅ Only show "Tap to clear old files" if validated temps still exist.
      final pending = await _storage.loadTrashValidated();
      if (pending.isNotEmpty) {
        await ForegroundNotifier.update(
          title: 'Compression finished',
          text: 'Tap to clear old files.',
        );
      } else {
        await ForegroundNotifier.update(
          title: 'Compression finished',
        );
      }
    } catch (_) {}

    _isRunningFlag = false;
    _isPausedFlag = false;
    _waitingReason = null;
    _activeFfmpegSessionId = null;
    _activeTempFile = null;
    _activeAssetId = null;

    try {
      await ForegroundNotifier.stop();
    } finally {
      if (!(_stopBarrier?.isCompleted ?? true)) {
        _stopBarrier!.complete();
      }
      _stopBarrier = null;
    }
    _log('Compression STOP (done or stopped)');
  }

  Future<void> _indexAssetsForJob(FolderJob job) async {
    final metas = <StorageVideo>[];
    try {
      await for (final video in _provider.listVideos(job.folderPath)) {
        metas.add(video);
      }
    } catch (e) {
      _log('Error indexing assets for album ${job.displayName}: $e');
    }

    metas.sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final Map<String, FileState> nextIndex = <String, FileState>{};
    for (final meta in metas) {
      final alreadyCompressed = job.completedSizes.containsKey(meta.id);
      nextIndex[meta.id] = FileState(
        originalBytes: meta.originalBytes,
        compressed: alreadyCompressed,
      );
    }

    job.fileIndex = nextIndex;
    job.totalBytes = job.mappedTotalBytes;
    job.processedBytes = job.mappedCompressedBytes;
  }

  Future<StorageVideo?> _findNextAssetForJob(FolderJob job) async {
    for (final entry in job.fileIndex.entries) {
      final id = entry.key;
      final fs = entry.value;
      if (fs.compressed) continue;

      final asset = await _provider.getVideo(id);
      if (asset == null) {
        _markAssetDone(job, id, fs.originalBytes);
        continue;
      }
      return asset;
    }
    return null;
  }
}
