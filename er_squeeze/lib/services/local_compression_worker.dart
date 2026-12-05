import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';

import '../models/folder_job.dart';
import '../models/job_status.dart';
import '../models/trash_item.dart';
import '../models/video_job.dart';
import '../providers/local_storage_provider.dart';
import '../providers/storage_provider.dart';
import '../services/foreground_notifier.dart';
import '../services/storage.dart';
import '../services/video_processor.dart';
import 'storage_space_helper.dart';
import 'file_integrity.dart';
import 'resource_guard.dart';
import 'video_job_repository.dart';

/// Coordinates scanning video albums via MediaStore (photo_manager),
/// re-encoding videos, progress accounting, and foreground notifications.
class LocalCompressionWorker {

  final StorageService _storage = StorageService();
  final StorageProvider _provider = LocalStorageProvider();
  final ResourceGuard _resourceGuard = ResourceGuard();
  final DeviceResourceMonitor _resourceMonitor = DeviceResourceMonitor();
  String? _waitingReason;

  bool _isRunningFlag = false;
  bool _isPausedFlag = false;
  bool _cancelRequested = false;
  bool _destroying = false;
  bool _finishing = false;
  bool _failed = false;
  bool _pauseRequested = false;
  bool _stopRequested = false;
  int? _activeFfmpegSessionId;
  Completer<void>? _stopBarrier;


  bool get isRunning => _stopBarrier != null;
  bool get isPaused => _isPausedFlag;
  String? get waitingReason => _waitingReason;

  void reportState() {
    FlutterForegroundTask.sendDataToMain({
      'paused': _isPausedFlag,
      'waitingReason': _waitingReason,
    });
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
    _failed = false;
    _stopBarrier = Completer<void>();
    _log('Compression START');
    _cancelRequested = false;
    try {
      await _run();
    } catch (e) {
      _failed = true;
      _log('Compression stopped: $e');
      await ForegroundNotifier.update(text: 'Compression interrupted. Open Squeeze to try again.');
    } finally {
      await _finish();
    }
  }

  Future<void> _run() async {
    final jobs = await _storage.loadJobs();
    final options = await _storage.loadOptions();
    final suffix = (options['suffix'] ?? '_compressed').toString();
    final keepOriginal = (options['keepOriginal'] ?? false) as bool;

    final folders = await _provider.listFolders();
    final folderIds = folders.map((folder) => folder.id).toSet();

    final videoProcessor = VideoProcessor();
    final repository = await VideoJobRepository.open();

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
      if (!_isRunningFlag) break;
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
        final key = VideoJobKey(
          source: asset.source,
          videoId: asset.id,
          revision: sourceDigest,
        );
        final initial = VideoJob(
          key: key,
          name: asset.name,
          originalBytes: inputBytes,
        );
        await repository.enqueue(initial);
        var record = (await repository.find(key)) ?? initial;

        // A saved copy from an earlier interrupted or completed run is reused
        // only after its content is verified, never from a legacy done flag.
        if (keepOriginal &&
            (record.stage == VideoJobStage.completed ||
                record.stage == VideoJobStage.verifying) &&
            record.remoteOutputId != null &&
            record.remoteOutputId != asset.id &&
            record.outputSha256 != null &&
            record.compressedBytes != null) {
          final saved = await AssetEntity.fromId(record.remoteOutputId!);
          final savedFile = await saved?.file;
          if (savedFile != null && await FileIntegrity.matches(
              savedFile, record.compressedBytes!, record.outputSha256!)) {
            await repository.saveCheckpoint(record.checkpoint(
              VideoJobStage.completed,
              compressedBytes: record.compressedBytes,
              remoteOutputId: record.remoteOutputId,
              outputSha256: record.outputSha256,
            ));
            _markAssetDone(job, asset.id, inputBytes);
            await _storage.saveJobs(jobs);
            continue;
          }
        }
        if (!_isRunningFlag || _isPausedFlag) continue;
        record = record.checkpoint(VideoJobStage.encoding, newAttempt: true);
        await repository.saveCheckpoint(record);
        _cancelRequested = false;

        // Encode into private storage, preserving container/extension.
        final handle = await videoProcessor.encodeToTempSameContainer(
          file,
          targetCrf: 23,
        );

        // Track the session for cooperative cancellation.
        _activeFfmpegSessionId = await handle.session.getSessionId();

        // Only the owning loop removes output, after FFmpeg has stopped.
        var cancellationSent = false;
        final monitorClock = Stopwatch()..start();
        while (true) {
          if (monitorClock.elapsed >= const Duration(seconds: 5)) {
            monitorClock.reset();
            final sample = await _resourceMonitor.sample();
            final reason = _resourceGuard.observe(sample, encoding: true) ??
                ((sample.availableStorage ?? (64 * 1024 * 1024)) <
                        32 * 1024 * 1024
                    ? 'Waiting for enough free storage'
                    : null);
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
          await videoProcessor.discardTemp(handle.tempFile);
          await repository.saveCheckpoint(record.checkpoint(VideoJobStage.waiting));

          // Clear active tracking
          _activeFfmpegSessionId = null;

          // If stop was requested, break out.
          if (!_isRunningFlag) break;

          // If paused, loop will idle at top until resume.
          continue;
        }

        // ✅ Success path
        if (rc != null && rc.isValueSuccess()) {
          final originalSize = await videoProcessor.safeLength(file);
          final compressedSize = await videoProcessor.safeLength(handle.tempFile);
          await repository.saveCheckpoint(record.checkpoint(VideoJobStage.validating));

          // ✅ If output is not smaller: discard and keep original
          final smaller =
              await videoProcessor.validateOutput(file, handle.tempFile) &&
              await FileIntegrity.matches(file, originalSize, sourceDigest);
          if (!smaller) {
            await videoProcessor.discardTemp(handle.tempFile);
            await repository.saveCheckpoint(record.checkpoint(VideoJobStage.skipped));
            _markAssetDone(job, asset.id, originalSize);
            await _storage.saveJobs(jobs);

            _activeFfmpegSessionId = null;
            continue;
          }

          if (!_isRunningFlag || _isPausedFlag || _cancelRequested) {
            await videoProcessor.discardTemp(handle.tempFile);
            await repository.saveCheckpoint(record.checkpoint(VideoJobStage.waiting));
            _activeFfmpegSessionId = null;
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
            await repository.saveCheckpoint(record.checkpoint(
              VideoJobStage.awaitingReplacement,
              compressedBytes: compressedSize,
              stagedOutputPath: handle.tempFile.path,
              outputSha256: item.outputSha256,
            ));
            job.compressedPaths.add(handle.tempFile.path);
          } else {
            // Use the media library to publish under scoped storage.
            final entity = await AssetEntity.fromId(asset.id);
            final stem = p.basenameWithoutExtension(file.path);
            final safeSuffix = suffix.trim().isEmpty
                ? '_compressed'
                : suffix.trim().replaceAll('/', '_').replaceAll('\\', '_');
            final digest = await FileIntegrity.digest(handle.tempFile);
            final copy = await PhotoManager.editor.saveVideo(
              handle.tempFile,
              title: '$stem$safeSuffix${handle.ext}',
              relativePath: Platform.isAndroid ? entity?.relativePath : null,
            );
            if (copy == null || copy.id == asset.id) {
              throw StateError('The compressed copy could not be saved');
            }
            await repository.saveCheckpoint(record.checkpoint(
              VideoJobStage.verifying,
              compressedBytes: compressedSize,
              stagedOutputPath: handle.tempFile.path,
              remoteOutputId: copy.id,
              outputSha256: digest,
            ));
            final savedFile = await copy.file;
            if (savedFile == null ||
                !await FileIntegrity.matches(savedFile, compressedSize, digest)) {
              throw StateError('The compressed copy could not be verified');
            }
            await repository.saveCheckpoint(record.checkpoint(
              VideoJobStage.completed,
              compressedBytes: compressedSize,
              remoteOutputId: copy.id,
              outputSha256: digest,
            ));
            job.compressedPaths.add(savedFile.path);
            await videoProcessor.discardTemp(handle.tempFile);
          }

          _markAssetDone(job, asset.id, originalSize);
          await _storage.saveJobs(jobs);

          await ForegroundNotifier.update(
            title: 'Squeezing ${_composeDisplayTitle(job)}',
            text: keepOriginal ? '' : _buildNotificationText(job),
          );

          // Clear active tracking
          _activeFfmpegSessionId = null;

          final isLast = _isLastAssetInJob(job, asset.id);
          if (!isLast) {
            for (int i = 0; i < 60; i++) {
              if (!_isRunningFlag || _isPausedFlag) break;
              await Future<void>.delayed(const Duration(seconds: 1));
            }
          }
        } else {
          // Error (non-cancel): record logs and mark asset to avoid infinite loop.
          job.errorMessage = 'Video encoding failed';
          await videoProcessor.discardTemp(handle.tempFile);
          await repository.saveCheckpoint(record.checkpoint(VideoJobStage.failed));

          // Mark done so we don't spin forever on a bad asset.
          _markAssetDone(job, asset.id, 0);
          await _storage.saveJobs(jobs);

          // Clear active tracking
          _activeFfmpegSessionId = null;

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

  /// Stop at a durable boundary. Manual pause releases the foreground service
  /// instead of holding a wake lock while no compression is running.
  Future<void> requestStop({required bool paused}) async {
    if (_stopRequested) return;
    _stopRequested = true;
    _pauseRequested = paused;
    _isPausedFlag = paused;
    _isRunningFlag = false;
    _cancelRequested = true;
    // Keep an explicit stop from being auto-resumed if the UI is killed
    // before it finishes clearing the selected jobs.
    await _storage.saveOptions(manualPause: true, runRequested: false);
    reportState();
  }

  /// The platform can terminate the service, including at its time limit.
  /// Never delete temporary or staged files while an encoder may be writing.
  Future<void> onServiceDestroyed() async {
    _destroying = true;
    _isRunningFlag = false;
    _cancelRequested = true;
    final id = _activeFfmpegSessionId;
    if (id != null) {
      try {
        await FFmpegKit.cancel(id);
      } catch (_) {}
    }
    if (!_finishing) {
      try {
        await _stopBarrier?.future.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }

  void _log(String message) {
    // print(message);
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
    _finishing = true;
    try {
      if (!_destroying) {
        if (!_stopRequested) {
          await _storage.saveOptions(
            manualPause: _failed,
            runRequested: false,
          );
        }
        final pending = await _storage.loadTrashValidated();
        final title = _failed
            ? 'Compression interrupted'
            : _pauseRequested
                ? 'Compression paused'
                : _stopRequested
                    ? 'Compression stopped'
                    : 'Compression finished';
        await ForegroundNotifier.update(
          title: title,
          text: pending.isNotEmpty ? 'Open Squeeze to clear old files.' : '',
        );
      }
    } catch (_) {}
    _isRunningFlag = false;
    _waitingReason = null;
    _activeFfmpegSessionId = null;
    reportState();
    try {
      if (!_destroying) await ForegroundNotifier.stop();
    } finally {
      if (!(_stopBarrier?.isCompleted ?? true)) {
        _stopBarrier!.complete();
      }
      _stopBarrier = null;
    }
  }

  Future<void> _indexAssetsForJob(FolderJob job) async {
    final metas = <StorageVideo>[];
    await for (final video in _provider.listVideos(job.folderPath)) {
      if (!_isRunningFlag) return;
      metas.add(video);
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
