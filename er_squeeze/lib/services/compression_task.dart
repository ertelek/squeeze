import 'dart:async';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'local_compression_worker.dart';

@pragma('vm:entry-point')
void startCompressionTask() {
  FlutterForegroundTask.setTaskHandler(CompressionTaskHandler());
}

class CompressionTaskHandler extends TaskHandler {
  final LocalCompressionWorker _worker = LocalCompressionWorker();

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // Do not block onStart: the plugin must remain able to deliver controls.
    unawaited(_worker.start());
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    _worker.reportState();
  }

  @override
  void onReceiveData(Object data) {
    if (data == 'pause') {
      unawaited(_worker.requestStop(paused: true));
    } else if (data == 'stop') {
      unawaited(_worker.requestStop(paused: false));
    } else if (data == 'status') {
      _worker.reportState();
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    await _worker.onServiceDestroyed();
  }
}
