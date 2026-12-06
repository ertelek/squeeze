import 'dart:async';
import 'dart:io';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models/cloud_account.dart';
import 'cloud_schedule.dart';
import 'cloud_network_gate.dart';
import 'compression_task.dart';
import 'foreground_notifier.dart';
import 'local_replacement_service.dart';
import 'storage.dart';

/// UI-side controller. Only the service worker writes processing checkpoints.
/// Permission prompts and original-removal confirmations stay in the UI.
class CompressionManager {
  static final CompressionManager _instance = CompressionManager._();
  factory CompressionManager() => _instance;

  CompressionManager._() {
    FlutterForegroundTask.addTaskDataCallback(_onTaskData);
  }

  final StorageService _storage = StorageService();
  bool _running = false;
  bool _paused = false;
  bool _stopping = false;
  bool _clearing = false;
  Future<void>? _starting;
  String? _waitingReason;
  bool _cloud = false;
  bool get isCloudRun => _cloud;
  String? _currentVideo;
  String? get currentVideo => _currentVideo;

  bool get isRunning => _running || _starting != null || _stopping || _clearing;
  bool get isPaused => _paused;
  String? get waitingReason => _waitingReason;

  void restorePaused() => _paused = true;

  void _onTaskData(Object data) {
    if (data is! Map) return;
    if (!_stopping) _paused = data['paused'] == true;
    _waitingReason = data['waitingReason'] as String?;
    _cloud = data['cloud'] == true;
    _currentVideo = data['currentVideo'] as String?;
  }

  Future<void> syncServiceState() async {
    if (!Platform.isAndroid || _starting != null || _stopping) return;
    final scheduled = await CloudSchedule.state();
    final options = await _storage.loadOptions();
    if (scheduled['active'] == true) {
      _running = true;
      _cloud = true;
      _paused = scheduled['paused'] == true;
      _currentVideo = scheduled['currentVideo'] as String?;
      final saved = options['cloudSelection'];
      final wifiOnly = saved is Map && saved['allowMobileData'] != true;
      _waitingReason = scheduled['running'] == true
          ? scheduled['waitingReason'] as String?
          : wifiOnly && !await CloudNetworkGate.hasWifi()
              ? 'Waiting for Wi-Fi' : 'Waiting to start';
      return;
    }
    _running = await FlutterForegroundTask.isRunningService;
    if (_running) {
      _cloud = (await _storage.loadOptions())['cloudSelection'] is Map;
      FlutterForegroundTask.sendDataToTask('status');
    } else {
      _paused = options['manualPause'] == true;
      _cloud = options['cloudSelection'] is Map;
      _waitingReason = null;
      _currentVideo = null;
    }
  }

  Future<void> start({CloudSelection? cloud, bool local = false}) async {
    if (_starting != null || _stopping || _clearing) return;
    final future = _start(cloud: cloud, local: local);
    _starting = future;
    try {
      await future;
    } catch (_) {
      // Do not write to the journal if the service actually started.
      if (Platform.isAndroid && !await FlutterForegroundTask.isRunningService &&
          (await CloudSchedule.state())['active'] != true) {
        await _storage.saveOptions(manualPause: true, runRequested: false);
        _paused = true;
      }
      _toast('Could not start compression. Please try again.');
    } finally {
      _starting = null;
    }
  }

  Future<void> _start({CloudSelection? cloud, required bool local}) async {
    if (!Platform.isAndroid) {
      _toast('Background compression is available on Android.');
      return;
    }
    if ((await CloudSchedule.state())['active'] == true) {
      _running = true;
      _cloud = true;
      return;
    }
    if (await FlutterForegroundTask.isRunningService) {
      _running = true;
      return;
    }

    final options = await _storage.loadOptions();
    final saved = options['cloudSelection'];
    final selection = local ? null : cloud ?? (saved is Map
        ? CloudSelection.fromMap(Map<String, dynamic>.from(saved)) : null);
    _cloud = selection != null;
    if (!_cloud) {
    final permission = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        iosAccessLevel: IosAccessLevel.readWrite,
        androidPermission: AndroidPermission(
          type: RequestType.video,
          mediaLocation: false,
        ),
      ),
    );
    if (permission == PermissionState.limited ||
        !(permission.isAuth || permission.hasAccess)) {
      _toast('Please allow full video access to start compression.');
      return;
    }
    }
    await Permission.notification.request();
    // Complete UI writes before starting the service's exclusive writer.
    await _storage.saveOptions(
      manualPause: false, runRequested: true,
      clearCloudSelection: selection == null,
      cloudSelection: selection?.toMap(), cloudMessage: '',
    );
    _paused = false;
    _waitingReason = null;
    if (selection != null) {
      await CloudSchedule.start(allowMobileData: selection.allowMobileData);
      _running = (await CloudSchedule.state())['active'] == true;
      if (!selection.allowMobileData && !await CloudNetworkGate.hasWifi()) {
        _waitingReason = 'Waiting for Wi-Fi';
      }
    } else {
      await ForegroundNotifier.init();
      await ForegroundNotifier.start(
        title: 'Setting things up',
        text: 'Preparing to squeeze…',
        callback: startCompressionTask,
      );
      _running = await FlutterForegroundTask.isRunningService;
    }
  }

  Future<void> _waitForStop(String command, Duration timeout) async {
    final start = _starting;
    if (start != null) {
      // start() handles its own errors; do not write while a service is starting.
      try {
        await start.timeout(timeout);
      } on TimeoutException {
        rethrow;
      } catch (_) {}
    }
    if (!Platform.isAndroid) return;
    final watch = Stopwatch()..start();
    while (true) {
      final scheduled = (await CloudSchedule.state())['active'] == true;
      final service = await FlutterForegroundTask.isRunningService;
      if (!scheduled && !service) break;
      if (scheduled) await CloudSchedule.stop();
      if (service) FlutterForegroundTask.sendDataToTask(command);
      if (watch.elapsed >= timeout) {
        throw TimeoutException('Compression is finishing a safe operation', timeout);
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    _running = false;
    _waitingReason = null;
  }

  Future<void> pause() async {
    if (_stopping || _clearing) return;
    _stopping = true;
    try {
      await _waitForStop('pause', const Duration(seconds: 30));
      await _storage.saveOptions(manualPause: true, runRequested: false);
      _paused = true;
    } on TimeoutException {
      _toast('Finishing the current operation before pausing.');
    } finally {
      _stopping = false;
    }
  }

  Future<void> resume() async {
    if (_stopping || _clearing || _starting != null) return;
    await start();
  }

  Future<void> stopAndWait({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_stopping || _clearing) {
      throw TimeoutException('Another operation is finishing');
    }
    _stopping = true;
    try {
      await _waitForStop('stop', timeout);
      await _storage.saveOptions(manualPause: !_cloud, runRequested: false, clearCloudSelection: true);
      _paused = false;
      _cloud = false;
    } finally {
      _stopping = false;
    }
  }

  Future<void> stop() => stopAndWait();

  Future<void> clearOldFiles() async {
    if (_clearing || _stopping || _starting != null) return;
    _clearing = true;
    var restart = false;
    try {
      if (Platform.isAndroid && (await CloudSchedule.state())['active'] == true) {
        _toast('Pause cloud compression before clearing phone files.');
        return;
      }
      final wasPaused = _paused;
      final wasRunning = Platform.isAndroid &&
          await FlutterForegroundTask.isRunningService;
      // The service must relinquish ownership before the UI updates the
      // replacement journal. Never stop it forcibly while writing files.
      if (wasRunning) {
        await _waitForStop('stop', const Duration(seconds: 30));
      }
      restart = wasRunning && !wasPaused;
      await LocalReplacementService().clearOldFiles();
    } on TimeoutException {
      _toast('Finishing the current operation. Try clearing old files again.');
    } finally {
      _clearing = false;
    }
    if (restart) unawaited(start());
  }

  void _toast(String message) {
    Fluttertoast.showToast(msg: message, toastLength: Toast.LENGTH_LONG);
  }
}
