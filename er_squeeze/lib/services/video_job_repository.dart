import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';

import '../models/video_job.dart';
import '../providers/storage_provider.dart';

/// Small, versioned queue store for a single owning worker. All operations
/// through this instance are serialized; the UI must not open another writer.
/// Keep it in application-support storage, not the evictable cache directory.
class VideoJobRepository {
  VideoJobRepository(this.file);

  static Future<VideoJobRepository> open() async {
    final directory = await getApplicationSupportDirectory();
    return VideoJobRepository(File('${directory.path}/video_jobs.json'));
  }

  final File file;
  Future<void> _tail = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<Map<VideoJobKey, VideoJob>> _read() async {
    if (!await file.exists()) return {};
    final root = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (root['schemaVersion'] != 1) {
      throw const FormatException('Unsupported video queue schema');
    }
    final result = <VideoJobKey, VideoJob>{};
    for (final raw in root['jobs'] as List) {
      final job = VideoJob.fromMap(Map<String, dynamic>.from(raw as Map));
      if (result.containsKey(job.key)) {
        throw const FormatException('Duplicate video job key');
      }
      result[job.key] = job;
    }
    return result;
  }

  Future<void> _write(Map<VideoJobKey, VideoJob> jobs) async {
    await file.parent.create(recursive: true);
    // Write to a sibling file, flush, then atomically replace on Android/iOS.
    // A crash before rename leaves the last committed snapshot intact.
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'jobs': jobs.values.map((job) => job.toMap()).toList(),
      }),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  Future<List<VideoJob>> load() =>
      _serialize(() async => (await _read()).values.toList());

  Future<VideoJob?> find(VideoJobKey key) =>
      _serialize(() async => (await _read())[key]);

  /// Discovery is idempotent and cannot reset an existing checkpoint.
  Future<bool> enqueue(VideoJob job) => _serialize(() async {
        if (job.stage != VideoJobStage.queued) {
          throw ArgumentError('New jobs must be queued');
        }
        final jobs = await _read();
        if (jobs.containsKey(job.key)) return false;
        jobs[job.key] = job;
        await _write(jobs);
        return true;
      });

  /// Remove account-specific records only while no worker owns the queue.
  Future<void> removeSource(StorageSourceId source) => _serialize(() async {
        final jobs = await _read();
        jobs.removeWhere((key, _) => key.source == source);
        await _write(jobs);
      });

  /// A worker writes its checkpoint after completing a durable stage.
  Future<void> saveCheckpoint(VideoJob job) => _serialize(() async {
        final jobs = await _read();
        if (!jobs.containsKey(job.key)) {
          throw StateError('Cannot checkpoint a job that was not queued');
        }
        jobs[job.key] = job;
        await _write(jobs);
      });
}
