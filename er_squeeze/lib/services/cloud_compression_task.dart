import 'dart:async';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'cloud_compression_worker.dart';

@pragma('vm:entry-point')
void startCloudCompressionTask() {
  FlutterForegroundTask.setTaskHandler(CloudCompressionTaskHandler());
}

class CloudCompressionTaskHandler extends TaskHandler {
  final _worker = CloudCompressionWorker();

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    unawaited(_worker.start());
  }

  @override
  void onRepeatEvent(DateTime timestamp) => _worker.reportState();

  @override
  void onReceiveData(Object data) {
    if (data == 'pause' || data == 'stop') {
      unawaited(_worker.requestStop(paused: data == 'pause'));
    } else if (data == 'status') {
      _worker.reportState();
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) => _worker.destroy();
}
