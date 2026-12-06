import 'dart:async';
import 'package:flutter/services.dart';
import '../providers/cloud_storage_provider.dart';

/// Worker-isolate transfer gate. On Android, sockets opened for Wi-Fi-only
/// work are bound to an unmetered Wi-Fi network rather than the mobile default.
class CloudNetworkGate {
  CloudNetworkGate({required this.allowMobileData, required this.cancelled,
    required this.onWaiting});
  static const _channel = MethodChannel('er_squeeze/cloud_network');
  static CloudNetworkGate? active;
  final bool allowMobileData;
  final bool Function() cancelled;
  final Future<void> Function(bool waiting) onWaiting;

  static Future<bool> hasWifi() async {
    try {
      return await _channel.invokeMethod<bool>('hasWifi') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> ready() async {
    if (allowMobileData) return true;
    try {
      return await _channel.invokeMethod<bool>('bindWifi') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> wait() async {
    var waiting = false;
    try {
      while (true) {
        if (cancelled()) throw const CloudCancelled();
        if (await ready()) return;
        if (!waiting) {
          waiting = true;
          await onWaiting(true);
        }
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    } finally {
      if (waiting && !cancelled()) await onWaiting(false);
    }
  }

  static Future<void> beforeRequest() async {
    await active?.wait();
  }

  Future<void> release() async {
    if (identical(active, this)) active = null;
    if (!allowMobileData) {
      try { await _channel.invokeMethod<void>('releaseWifi'); } catch (_) {}
    }
  }
}
