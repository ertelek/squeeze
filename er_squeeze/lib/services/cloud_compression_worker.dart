import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cloud_account.dart';
import '../models/video_job.dart';
import '../providers/cloud_storage_provider.dart';
import '../providers/cloud_provider_registry.dart';
import 'file_integrity.dart';
import 'cloud_network_gate.dart';
import 'foreground_notifier.dart';
import 'google_drive_auth.dart';
import 'resource_guard.dart';
import 'storage.dart';
import 'video_job_repository.dart';
import 'video_processor.dart';

class CloudCompressionWorker {
  final _storage = StorageService();
  final _guard = ResourceGuard();
  final _monitor = DeviceResourceMonitor();
  final _processor = VideoProcessor();
  bool _cancelled = false;
  bool _paused = false;
  bool _destroyed = false;
  bool _finishing = false;
  String? _message;
  String? _current;
  String _providerName = 'Cloud storage';
  int? _session;
  CloudStorageProvider? _provider;
  CloudNetworkGate? _network;
  int _completed = 0;
  int _skipped = 0;
  int _failed = 0;

  void reportState() {
    FlutterForegroundTask.sendDataToMain({
      'paused': _paused,
      'waitingReason': _finishing ? null : _message,
      'cloud': true,
      'currentVideo': _current,
      'completed': _completed,
      'skipped': _skipped,
      'failed': _failed,
    });
  }

  Future<void> _notify(String title, String text) async {
    reportState();
    await ForegroundNotifier.update(title: title, text: text);
  }

  Future<void> requestStop({required bool paused}) async {
    if (_cancelled || _finishing) return;
    _paused = true;
    _cancelled = true;
    await _storage.saveOptions(manualPause: true, runRequested: false);
    _provider?.close();
    reportState();
  }

  Future<void> destroy() async {
    _destroyed = true;
    _cancelled = true;
    _provider?.close();
    final id = _session;
    if (id != null) {
      try { await FFmpegKit.cancel(id); } catch (_) {}
    }
    await _network?.release();
  }

  void _checkCancelled() {
    if (_cancelled) throw const CloudCancelled();
  }

  Future<void> start() async {
    Directory? scratch;
    var failed = false;
    try {
      final options = await _storage.loadOptions();
      final raw = options['cloudSelection'];
      if (raw is! Map) throw const CloudTransferException('Choose videos to squeeze');
      final selection = CloudSelection.fromMap(Map<String, dynamic>.from(raw));
      if (selection.fileIds.isEmpty) {
        throw const CloudTransferException('Choose videos again to grant file access');
      }
      final account = selection.account;
      _providerName = CloudProviderRegistry.name(account.source.provider);
      final network = CloudNetworkGate(
        allowMobileData: selection.allowMobileData,
        cancelled: () => _cancelled,
        onWaiting: (waiting) async {
          _message = waiting ? 'Waiting for Wi-Fi' : null;
          await _notify('Squeezing $_providerName', _message ?? 'Getting ready');
        },
      );
      _network = network;
      CloudNetworkGate.active = network;
      await network.wait();
      final provider = await CloudProviderRegistry.connect(account);
      _provider = provider;
      _checkCancelled();
      final base = await getTemporaryDirectory();
      scratch = Directory(p.join(base.path, 'squeeze_cloud_download'));
      if (await scratch.exists()) await scratch.delete(recursive: true);
      await scratch.create(recursive: true);
      final repository = await VideoJobRepository.open();
      for (final id in selection.fileIds) {
        _checkCancelled();
        _message = null;
        while (true) {
          await network.wait();
          try {
            final video = await provider.selectedVideo(id);
            if (video == null ||
                (selection.selectedVersions.isNotEmpty &&
                    selection.selectedVersions[id] != video.revision)) {
              _skipped++;
              break;
            }
            _current = video.name;
            await _notify('Squeezing $_providerName', video.name);
            await _process(provider, repository, video, scratch, selection.outputFolder?.id);
            break;
          } catch (_) {
            _checkCancelled();
            if (await network.ready()) rethrow;
            await network.wait();
          }
        }
      }
      _current = null;
      _message = '$_completed copies verified · $_skipped skipped'
          '${_failed == 0 ? '' : ' · $_failed failed'}';
    } on CloudAuthorizationRequired {
      failed = true;
      _message = 'Reconnect $_providerName to continue';
    } on CloudCancelled {
      // The persisted selection and checkpoints remain available.
    } on CloudTransferException catch (error) {
      failed = !_cancelled;
      _message = _cancelled ? null : error.message;
    } catch (_) {
      failed = !_cancelled;
      _message = _cancelled ? null : 'Cloud processing interrupted. Try again.';
    } finally {
      _finishing = true;
      _provider?.close();
      await _network?.release();
      if (scratch != null) {
        try { await scratch.delete(recursive: true); } catch (_) {}
      }
      if (!_destroyed) {
        try {
          await _storage.saveOptions(
            manualPause: _paused || failed,
            runRequested: false,
            cloudMessage: _message ?? '',
          );
          await _notify(
            failed ? '$_providerName needs attention' : _cancelled ? 'Compression paused' : '$_providerName finished',
            _message ?? '$_completed copies saved · $_skipped skipped',
          );
        } finally {
          await ForegroundNotifier.stop();
        }
      }
    }
  }

  Future<void> _waitForResources(int requiredBytes) async {
    while (true) {
      _checkCancelled();
      final sample = await _monitor.sample();
      final reason = _guard.observe(sample, encoding: false);
      _message = !ResourceGuard.hasStagingSpace(sample, requiredBytes)
          ? 'Waiting for enough free storage'
          : reason;
      if (_message == null && !_guard.needsIdleConfirmation) return;
      if (_message != null) await _notify('Squeezing $_providerName', _message!);
      await Future<void>.delayed(const Duration(seconds: 5));
    }
  }

  Future<void> _process(
    CloudStorageProvider provider,
    VideoJobRepository repository,
    CloudVideo source,
    Directory scratch,
    String? outputFolderId,
  ) async {
    final revision = source.revision;
    if (revision == null || revision.isEmpty) return;
    final key = VideoJobKey(source: source.source, videoId: source.id, revision: revision);
    final initial = VideoJob(key: key, name: source.name, originalBytes: source.originalBytes);
    await repository.enqueue(initial);
    var job = (await repository.find(key)) ?? initial;
    final savedId = job.remoteOutputId;
    final savedBytes = job.compressedBytes;
    final savedDigest = job.outputSha256;
    final savedPath = job.stagedOutputPath;
    File? output = savedPath == null ? null : File(savedPath);
    // Reconcile an ambiguous upload before starting another mutation.
    if (savedId != null && savedId != source.id &&
        savedBytes != null && savedDigest != null) {
      if (await provider.verifyCopy(savedId, savedBytes, savedDigest, output)) {
        await repository.saveCheckpoint(job.checkpoint(
          VideoJobStage.completed,
          compressedBytes: savedBytes, outputSha256: savedDigest, remoteOutputId: savedId,
        ));
        if (output != null) await _processor.discardTemp(output);
        _completed++;
        return;
      }
      // Never create a second copy automatically if a previously verified
      // output was changed or removed by the user.
      if (job.stage == VideoJobStage.completed) {
        _skipped++;
        return;
      }
      // Check for an existing unverified output before reissuing any upload,
      // including when a previously staged file is still available.
      if (await provider.video(savedId) != null) {
        throw const CloudTransferException('An existing compressed copy needs review');
      }
      if (output != null && await FileIntegrity.matches(output, savedBytes, savedDigest)) {
        await _upload(provider, repository, source, job, output, savedId, savedBytes, savedDigest, outputFolderId);
        _completed++;
        return;
      }
    }
    if (job.stage == VideoJobStage.skipped) {
      _skipped++;
      return;
    }
    await _waitForResources(source.originalBytes * 2);
    final extension = p.extension(source.name).toLowerCase();
    // Container must match the source, not a user-controlled path.
    if (!RegExp(r'^\.[a-z0-9]{1,6}$').hasMatch(extension)) {
      await repository.saveCheckpoint(job.checkpoint(VideoJobStage.skipped));
      _skipped++;
      return;
    }
    final input = File(p.join(scratch.path, 'input$extension'));
    try {
      job = job.checkpoint(VideoJobStage.downloading, newAttempt: true);
      await repository.saveCheckpoint(job);
      await _notify('Downloading video', source.name);
      await provider.download(source, input, () => _cancelled);
      _checkCancelled();
      if (await _processor.isAlreadyCompressedBySqueeze(input)) {
        await repository.saveCheckpoint(job.checkpoint(VideoJobStage.skipped));
        _skipped++;
        return;
      }
      while (true) {
        await _waitForResources(source.originalBytes);
        await repository.saveCheckpoint(job.checkpoint(VideoJobStage.encoding));
        await _notify('Compressing video', source.name);
        final handle = await _processor.encodeToTempSameContainer(input);
        _session = await handle.session.getSessionId();
        final clock = Stopwatch()..start();
        var interrupted = false;
        var sent = false;
        while (await handle.session.getReturnCode() == null) {
          if (clock.elapsed >= const Duration(seconds: 5)) {
            clock.reset();
            final sample = await _monitor.sample();
            _message = _guard.observe(sample, encoding: true) ??
                ((sample.availableStorage ?? 64 * 1024 * 1024) < 32 * 1024 * 1024
                    ? 'Waiting for enough free storage' : null);
            if (_message != null) {
              interrupted = true;
              await _notify('Squeezing $_providerName', _message!);
            }
          }
          if ((_cancelled || interrupted) && !sent && _session != null) {
            await FFmpegKit.cancel(_session);
            sent = true;
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        final rc = await handle.session.getReturnCode();
        _session = null;
        if (_cancelled || interrupted) {
          await _processor.discardTemp(handle.tempFile);
          await repository.saveCheckpoint(job.checkpoint(VideoJobStage.waiting));
          _checkCancelled();
          continue;
        }
        if (rc == null || !rc.isValueSuccess()) {
          await _processor.discardTemp(handle.tempFile);
          await repository.saveCheckpoint(job.checkpoint(VideoJobStage.failed));
          _failed++;
          return;
        }
        output = handle.tempFile;
        break;
      }
      await repository.saveCheckpoint(job.checkpoint(VideoJobStage.validating));
      final compressed = output;
      if (compressed == null) throw const CloudTransferException('No encoded output');
      if (!await _processor.validateOutput(input, compressed)) {
        await _processor.discardTemp(compressed);
        await repository.saveCheckpoint(job.checkpoint(VideoJobStage.skipped));
        _skipped++;
        return;
      }
      if (_cancelled) {
        await _processor.discardTemp(compressed);
        throw const CloudCancelled();
      }
      final bytes = await compressed.length();
      final digest = await FileIntegrity.digest(compressed);
      String outputId;
      try {
        outputId = savedId ?? await provider.reserveOutputId();
      } catch (_) {
        await _processor.discardTemp(compressed);
        rethrow;
      }
      // Persist output identity and integrity before issuing the upload.
      await _upload(provider, repository, source, job, compressed, outputId, bytes, digest, outputFolderId);
      _completed++;
    } finally {
      await _processor.discardTemp(input);
    }
  }

  Future<void> _upload(
    CloudStorageProvider provider,
    VideoJobRepository repository,
    CloudVideo source,
    VideoJob job,
    File output,
    String id,
    int bytes,
    String digest,
    String? outputFolderId,
  ) async {
    final staged = job.checkpoint(
      VideoJobStage.uploading,
      compressedBytes: bytes,
      stagedOutputPath: output.path,
      remoteOutputId: id,
      outputSha256: digest,
    );
    await repository.saveCheckpoint(staged);
    _checkCancelled();
    await _notify('Saving compressed copy', source.name);
    await provider.uploadCopy(source: source, outputId: id, file: output, cancelled: () => _cancelled, outputFolderId: outputFolderId);
    await repository.saveCheckpoint(staged.checkpoint(
      VideoJobStage.verifying,
      compressedBytes: bytes, stagedOutputPath: output.path, remoteOutputId: id, outputSha256: digest,
    ));
    if (!await provider.verifyCopy(id, bytes, digest, output)) {
      throw const CloudTransferException('Compressed copy could not be verified');
    }
    await repository.saveCheckpoint(staged.checkpoint(
      VideoJobStage.completed,
      compressedBytes: bytes, remoteOutputId: id, outputSha256: digest,
    ));
    await _processor.discardTemp(output);
  }
}
