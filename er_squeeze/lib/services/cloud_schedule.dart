import 'package:flutter/services.dart';

class CloudSchedule {
  static const _channel = MethodChannel('er_squeeze/cloud_schedule');

  static Future<void> start({required bool allowMobileData}) =>
      _channel.invokeMethod<void>('schedule', {'allowMobileData': allowMobileData});

  static Future<Map<String, dynamic>> state() async =>
      await _channel.invokeMapMethod<String, dynamic>('state') ?? {};

  static Future<void> stop() => _channel.invokeMethod<void>('stop');
}
