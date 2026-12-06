import 'dart:convert';
import 'dart:io';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../models/cloud_account.dart';
import '../providers/cloud_storage_provider.dart';
import '../providers/storage_provider.dart';
import 'cloud_network_gate.dart';
import 'google_drive_auth.dart';

class CloudOAuthConfig {
  const CloudOAuthConfig(this.provider, this.clientId, this.authorizeUrl,
      this.tokenUrl, this.scopes, this.extra);
  final String provider, clientId, authorizeUrl, tokenUrl;
  final List<String> scopes;
  final Map<String, String> extra;
  static const redirect = 'com.ertelek.squeeze.oauth:/callback';
  static const dropbox = CloudOAuthConfig(
    'dropbox', String.fromEnvironment('DROPBOX_CLIENT_ID'),
    'https://www.dropbox.com/oauth2/authorize',
    'https://api.dropboxapi.com/oauth2/token',
    ['account_info.read', 'files.metadata.read', 'files.content.read', 'files.content.write'],
    {'token_access_type': 'offline', 'force_reapprove': 'true'},
  );
  static const oneDrive = CloudOAuthConfig(
    'onedrive', String.fromEnvironment('ONEDRIVE_CLIENT_ID'),
    'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
    'https://login.microsoftonline.com/common/oauth2/v2.0/token',
    ['offline_access', 'User.Read', 'Files.ReadWrite'], {},
  );
  bool get configured => clientId.isNotEmpty;
  AuthorizationServiceConfiguration get service => AuthorizationServiceConfiguration(
    authorizationEndpoint: authorizeUrl, tokenEndpoint: tokenUrl);
}

class CloudToken {
  const CloudToken(this.access, this.refresh);
  final String access, refresh;
}

class CloudOAuth {
  static const _vault = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static String _key(StorageSourceId source) =>
      'cloud-token:' + source.provider + ':' + source.account;

  static Future<CloudToken> authorize(CloudOAuthConfig config) async {
    if (!config.configured) {
      throw const CloudTransferException('This cloud service has not been configured.');
    }
    try {
      final result = await const FlutterAppAuth().authorizeAndExchangeCode(
        AuthorizationTokenRequest(config.clientId, CloudOAuthConfig.redirect,
          serviceConfiguration: config.service, scopes: config.scopes,
          additionalParameters: config.extra,
          promptValues: config.provider == 'onedrive' ? ['select_account'] : null,
        ),
      );
      final access = result.accessToken;
      final refresh = result.refreshToken;
      if (access == null || refresh == null || access.isEmpty || refresh.isEmpty) {
        throw const CloudAuthorizationRequired();
      }
      return CloudToken(access, refresh);
    } catch (_) {
      throw const CloudAuthorizationRequired();
    }
  }

  static Future<void> save(CloudAccount account, CloudToken token) =>
      _vault.write(key: _key(account.source), value: token.refresh);

  static Future<CloudToken> renew(CloudOAuthConfig config, CloudAccount account) async {
    if (!config.configured || account.source.provider != config.provider) {
      throw const CloudAuthorizationRequired();
    }
    final refresh = await _vault.read(key: _key(account.source));
    if (refresh == null || refresh.isEmpty) throw const CloudAuthorizationRequired();
    await CloudNetworkGate.beforeRequest();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.postUrl(Uri.parse(config.tokenUrl));
      request.followRedirects = false;
      request.headers.contentType = ContentType('application', 'x-www-form-urlencoded');
      request.write(Uri(queryParameters: {
        'grant_type': 'refresh_token', 'refresh_token': refresh,
        'client_id': config.clientId,
        if (config.provider == 'onedrive') 'scope': config.scopes.join(' '),
      }).query);
      final response = await request.close().timeout(const Duration(seconds: 45));
      final body = await utf8.decoder.bind(response.timeout(const Duration(seconds: 45))).join();
      if (response.statusCode != 200) throw const CloudAuthorizationRequired();
      final data = jsonDecode(body) as Map;
      final access = data['access_token'] as String?;
      final updated = data['refresh_token'] as String? ?? refresh;
      if (access == null || access.isEmpty || updated.isEmpty) throw const CloudAuthorizationRequired();
      final token = CloudToken(access, updated);
      await save(account, token);
      return token;
    } finally { client.close(force: true); }
  }
  static Future<void> forget(CloudAccount account) => _vault.delete(key: _key(account.source));
}
