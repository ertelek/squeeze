import '../models/video_job.dart';
import '../providers/cloud_storage_provider.dart';
import 'video_job_repository.dart';

class CloudCleanup {
  /// A completed journal record identifies both the original and the verified
  /// output revision. No path-only or size-only removal is allowed.
  static Future<void> moveOriginalToTrash(VersionedCleanupProvider provider,
      VideoJobRepository repository, VideoJob job) async {
    final savedId = job.remoteOutputId;
    if (job.key.source != provider.account.source ||
        job.stage != VideoJobStage.completed || job.originalRemoved ||
        savedId == null || savedId == job.key.videoId ||
        job.verifiedOutputFileId == null || job.verifiedOutputRevision == null ||
        job.compressedBytes == null || job.compressedBytes! >= job.originalBytes) {
      throw const CloudTransferException('This copy needs review before removal');
    }
    final source = await provider.selectedVideo(job.key.videoId);
    final copy = await provider.video(savedId);
    if (source == null || source.revision != job.key.revision ||
        copy == null || copy.id != job.verifiedOutputFileId ||
        copy.revision != job.verifiedOutputRevision ||
        copy.originalBytes != job.compressedBytes || copy.id == source.id) {
      throw const CloudTransferException('A video changed. Nothing was removed.');
    }
    await provider.trashOriginal(job.key.videoId, job.key.revision);
    await repository.saveCheckpoint(job.checkpoint(
      VideoJobStage.completed, compressedBytes: job.compressedBytes,
      remoteOutputId: savedId, outputSha256: job.outputSha256,
      originalRemoved: true, verifiedOutputFileId: job.verifiedOutputFileId,
      verifiedOutputRevision: job.verifiedOutputRevision,
    ));
  }
}
