import 'package:flutter/services.dart';

class CloudAuthorizationRequired implements Exception {
  const CloudAuthorizationRequired();
}

class DrivePickerResult {
  const DrivePickerResult(this.token, this.ids);
  final String token;
  final List<String> ids;
}

class GoogleDriveAuth {
  static const _channel = MethodChannel('er_squeeze/google_drive_auth');

  Future<void> revoke(String email) =>
      _channel.invokeMethod<void>('revoke', {'email': email});

  Future<void> clearToken(String token) =>
      _channel.invokeMethod<void>('clearToken', {'token': token});

  Future<DrivePickerResult?> pick(String email, {bool folder = false}) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('pick', {
        'email': email,
        'folder': folder,
      });
      final token = result?['token'] as String?;
      final ids = (result?['ids'] as List? ?? []).whereType<String>()
          .where((id) => id.isNotEmpty).toSet().toList();
      if (ids.isEmpty) return null;
      if (token == null || token.isEmpty) throw const CloudAuthorizationRequired();
      return DrivePickerResult(token, ids);
    } on PlatformException catch (error) {
      if (error.code == 'cancelled') return null;
      throw const CloudAuthorizationRequired();
    }
  }

  Future<String> authorize({String? email, bool interactive = false}) async {
    try {
      final token = await _channel.invokeMethod<String>('authorize', {
        'email': email,
        'interactive': interactive,
      });
      if (token == null || token.isEmpty) throw const CloudAuthorizationRequired();
      return token;
    } on PlatformException {
      throw const CloudAuthorizationRequired();
    }
  }
}
