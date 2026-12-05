import 'package:flutter/services.dart';

class SqueezePlatform {
  static const resources = MethodChannel('er_squeeze/device_resources');
  static const storage = MethodChannel('er_squeeze/storage_space');
}
