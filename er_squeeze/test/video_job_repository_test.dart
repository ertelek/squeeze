import 'dart:io';

import 'package:er_squeeze/models/video_job.dart';
import 'package:er_squeeze/providers/storage_provider.dart';
import 'package:er_squeeze/services/video_job_repository.dart';
import 'package:flutter_test/flutter_test.dart';

VideoJob job({
  String account = 'one',
  String revision = 'v1',
  VideoJobStage stage = VideoJobStage.queued,
}) =>
    VideoJob(
      key: VideoJobKey(
        source: StorageSourceId(provider: 'drive', account: account),
        videoId: 'video',
        revision: revision,
      ),
      name: 'video.mp4',
      originalBytes: 100,
      stage: stage,
      compressedBytes: stage == VideoJobStage.completed ? 40 : null,
    );

void main() {
  late Directory directory;
  late File file;
  late VideoJobRepository repository;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('squeeze_queue_test');
    file = File('${directory.path}/queue.json');
    repository = VideoJobRepository(file);
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test('deduplication includes source account and revision', () async {
    expect(await repository.enqueue(job()), isTrue);
    expect(await repository.enqueue(job()), isFalse);
    expect(await repository.enqueue(job(account: 'two')), isTrue);
    expect(await repository.enqueue(job(revision: 'v2')), isTrue);
    expect(await repository.load(), hasLength(3));
  });

  test('checkpoint persists across repository instances', () async {
    await repository.enqueue(job());
    await repository.saveCheckpoint(job(stage: VideoJobStage.completed));
    final reopened = VideoJobRepository(file);
    expect(await reopened.enqueue(job()), isFalse);
    final saved = (await reopened.load()).single;
    expect(saved.stage, VideoJobStage.completed);
    expect(saved.compressedBytes, 40);
    expect(saved.key, job().key);
  });

  test('concurrent calls on the owner do not lose jobs', () async {
    await Future.wait([
      for (var i = 0; i < 10; i++)
        repository.enqueue(job(account: 'account-$i')),
    ]);
    expect(await repository.load(), hasLength(10));
  });

  test('failed checkpoint does not poison later operations', () async {
    await expectLater(repository.saveCheckpoint(job()), throwsStateError);
    expect(await repository.enqueue(job()), isTrue);
  });

  test('corrupt persisted queue is not silently replaced', () async {
    await file.writeAsString('not JSON');
    await expectLater(repository.enqueue(job()), throwsFormatException);
    expect(await file.readAsString(), 'not JSON');
  });

  test('interrupted snapshot does not replace last committed state', () async {
    await repository.enqueue(job());
    await File('${file.path}.tmp').writeAsString('partial');
    expect((await VideoJobRepository(file).load()).single.key, job().key);
  });
}
