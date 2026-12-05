import 'package:flutter/services.dart';

class CloudAuthorizationRequired implements Exception {
  const CloudAuthorizationRequired();
}

class GoogleDriveAuth {
  static const _channel = MethodChannel('er_squeeze/google_drive_auth');

  Future<void> revoke(String email) =>
      _channel.invokeMethod<void>('revoke', {'email': email});

  Future<void> clearToken(String token) =>
      _channel.invokeMethod<void>('clearToken', {'token': token});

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
