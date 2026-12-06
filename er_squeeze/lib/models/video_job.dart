import '../providers/storage_provider.dart';

/// Stable identity for a specific version of a video in a specific account.
/// Providers must obtain a reliable version before enqueueing an automatic job.
class VideoJobKey {
  VideoJobKey({
    required this.source,
    required this.videoId,
    required this.revision,
  }) {
    if (source.provider.isEmpty ||
        source.account.isEmpty ||
        videoId.isEmpty ||
        revision.isEmpty) {
      throw ArgumentError('Job identity must not be empty');
    }
  }

  final StorageSourceId source;
  final String videoId;
  final String revision;

  @override
  bool operator ==(Object other) =>
      other is VideoJobKey &&
      other.source == source &&
      other.videoId == videoId &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(source, videoId, revision);

  Map<String, dynamic> toMap() => {
        'source': source.toMap(),
        'videoId': videoId,
        'revision': revision,
      };

  factory VideoJobKey.fromMap(Map<String, dynamic> map) => VideoJobKey(
        source: StorageSourceId.fromMap(
          Map<String, dynamic>.from(map['source'] as Map),
        ),
        videoId: map['videoId'] as String,
        revision: map['revision'] as String,
      );
}

/// Names, not enum indexes, are persisted so new states can be added safely.
enum VideoJobStage {
  queued,
  downloading,
  encoding,
  validating,
  awaitingReplacement,
  uploading,
  verifying,
  waiting,
  completed,
  skipped,
  failed,
}

class VideoJob {
  VideoJob({
    required this.key,
    required this.name,
    required this.originalBytes,
    this.stage = VideoJobStage.queued,
    this.compressedBytes,
    this.attempts = 0,
    this.stagedOutputPath,
    this.remoteOutputId,
    this.outputSha256,
    this.originalRemoved = false,
    this.verifiedOutputFileId,
    this.verifiedOutputRevision,
  }) {
    if (originalBytes < 0 ||
        (compressedBytes != null && compressedBytes! < 0) ||
        attempts < 0) {
      throw ArgumentError('Invalid job counters');
    }
  }

  final VideoJobKey key;
  final String name;
  final int originalBytes;
  final VideoJobStage stage;
  final int? compressedBytes;
  final int attempts;

  /// Private durable staging only, never the original's path.
  final String? stagedOutputPath;
  final String? remoteOutputId;
  final String? outputSha256;
  final bool originalRemoved;
  final String? verifiedOutputFileId;
  final String? verifiedOutputRevision;

  VideoJob checkpoint(
    VideoJobStage next, {
    int? compressedBytes,
    String? stagedOutputPath,
    String? remoteOutputId,
    String? outputSha256,
    bool originalRemoved = false,
    String? verifiedOutputFileId,
    String? verifiedOutputRevision,
    bool newAttempt = false,
  }) =>
      VideoJob(
        key: key,
        name: name,
        originalBytes: originalBytes,
        stage: next,
        compressedBytes: compressedBytes,
        attempts: attempts + (newAttempt ? 1 : 0),
        stagedOutputPath: stagedOutputPath,
        remoteOutputId: remoteOutputId,
        outputSha256: outputSha256,
        originalRemoved: originalRemoved,
        verifiedOutputFileId: verifiedOutputFileId,
        verifiedOutputRevision: verifiedOutputRevision,
      );

  Map<String, dynamic> toMap() => {
        'key': key.toMap(),
        'name': name,
        'originalBytes': originalBytes,
        'stage': stage.name,
        'compressedBytes': compressedBytes,
        'attempts': attempts,
        'stagedOutputPath': stagedOutputPath,
        'remoteOutputId': remoteOutputId,
        'outputSha256': outputSha256,
        'originalRemoved': originalRemoved,
        'verifiedOutputFileId': verifiedOutputFileId,
        'verifiedOutputRevision': verifiedOutputRevision,
      };

  factory VideoJob.fromMap(Map<String, dynamic> map) => VideoJob(
        key: VideoJobKey.fromMap(
          Map<String, dynamic>.from(map['key'] as Map),
        ),
        name: map['name'] as String,
        originalBytes: map['originalBytes'] as int,
        stage: VideoJobStage.values.byName(map['stage'] as String),
        compressedBytes: map['compressedBytes'] as int?,
        attempts: map['attempts'] as int,
        stagedOutputPath: map['stagedOutputPath'] as String?,
        remoteOutputId: map['remoteOutputId'] as String?,
        outputSha256: map['outputSha256'] as String?,
        originalRemoved: map['originalRemoved'] == true,
        verifiedOutputFileId: map['verifiedOutputFileId'] as String?,
        verifiedOutputRevision: map['verifiedOutputRevision'] as String?,
      );
}
