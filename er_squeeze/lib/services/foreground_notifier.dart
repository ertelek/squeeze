import 'dart:io';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

class ForegroundNotifier {
  static Future<void> init() async {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'compress_progress',
        channelName: 'Compression Progress',
        channelDescription:
            'Shows current folder and progress while compressing',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        onlyAlertOnce: true,
        showWhen: true,
        // remove unsupported fields like isSticky, playSound defaults false
        // enableVibration/playSound can stay default false
        visibility: NotificationVisibility.VISIBILITY_PUBLIC,
      ),
      iosNotificationOptions: IOSNotificationOptions(
        showNotification: true,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        // ✅ required in recent versions
        eventAction: ForegroundTaskEventAction.repeat(2000),
        allowAutoRestart: false,
        stopWithTask: false,
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: false,
      ),
    );
  }

  static Future<void> start(
      {required String title, required String text,
       required Function callback, bool cloud = false}) async {
    if (!Platform.isAndroid) return;
    final result = await FlutterForegroundTask.startService(
      notificationTitle: title,
      notificationText: text,
      callback: callback,
      serviceTypes: [ForegroundServiceTypes.mediaProcessing,
        if (cloud) ForegroundServiceTypes.dataSync],
    );
    if (result is! ServiceRequestSuccess) {
      throw StateError('Foreground service could not start');
    }
  }

  static Future<void> update({String? title, String? text}) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      );
    } catch (_) {
      // Notifications are best effort; they must not interrupt a file commit.
    }
  }

  static Future<void> stop() async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    await FlutterForegroundTask.stopService();
  }
}
