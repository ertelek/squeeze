import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/cloud_account.dart';
import '../services/google_drive_auth.dart';
import '../services/cloud_network_gate.dart';
import 'cloud_storage_provider.dart';
import 'storage_provider.dart';

class DriveResponse {
  const DriveResponse(this.status, this.headers, this.body);
  final int status;
  final Map<String, String> headers;
  final String body;
  Map<String, dynamic> get json => Map<String, dynamic>.from(jsonDecode(body) as Map);
}

/// Only Google API hosts receive bearer tokens. Redirects are disabled.
class DriveTransport {
  DriveTransport(this._token, {HttpClient? client})
      : _client = client ?? HttpClient() {
    _client.connectionTimeout = const Duration(seconds: 20);
  }

  String _token;
  Future<String> Function(String expired)? renew;
  Future<String>? _renewing;

  Future<void> _refreshToken(String expired) async {
    if (_token != expired) return;
    final refresh = renew;
    if (refresh == null) throw const CloudAuthorizationRequired();
    final future = _renewing ??= refresh(expired);
    try {
      _token = await future;
    } finally {
      if (identical(_renewing, future)) _renewing = null;
    }
  }
  final HttpClient _client;
  static const timeout = Duration(seconds: 45);

  static bool trusted(Uri uri) =>
      uri.scheme == 'https' && uri.host == 'www.googleapis.com' &&
      uri.userInfo.isEmpty && uri.port == 443;

  Future<HttpClientRequest> _open(String method, Uri uri, String token) async {
    if (!trusted(uri)) throw const CloudTransferException('Untrusted Drive endpoint');
    await CloudNetworkGate.beforeRequest();
    final request = await _client.openUrl(method, uri).timeout(timeout);
    request.followRedirects = false;
    request.persistentConnection = false;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    return request;
  }

  Future<DriveResponse> request(String method, Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    bool retryAuth = true,
  }) async {
    final token = _token;
    final request = await _open(method, uri, token);
    headers.forEach((key, value) => request.headers.set(key, value));
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    } else if (method == 'POST' || method == 'PUT' || method == 'PATCH') {
      request.contentLength = 0;
    }
    final response = await request.close().timeout(timeout);
    final responseHeaders = <String, String>{};
    response.headers.forEach((key, values) => responseHeaders[key] = values.join(','));
    final text = await utf8.decoder.bind(response.timeout(timeout)).join();
    if (response.statusCode == 401) {
      if (!retryAuth) throw const CloudAuthorizationRequired();
      await _refreshToken(token);
      return requestAgain(method, uri, headers, body);
    }
    return DriveResponse(response.statusCode, responseHeaders, text);
  }

  Future<DriveResponse> requestAgain(String method, Uri uri,
      Map<String, String> headers, List<int>? body) =>
      request(method, uri, headers: headers, body: body, retryAuth: false);

  Future<void> download(Uri uri, File file, int expected, IsCancelled cancelled,
      {bool retryAuth = true}) async {
    final token = _token;
    final request = await _open('GET', uri, token);
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) {
      await response.drain<void>().timeout(timeout);
      if (response.statusCode == 401) {
        if (!retryAuth) throw const CloudAuthorizationRequired();
        await _refreshToken(token);
        if (cancelled()) throw const CloudCancelled();
        return download(uri, file, expected, cancelled, retryAuth: false);
      }
      throw CloudTransferException('Could not download video', status: response.statusCode);
    }
    final sink = file.openWrite();
    var bytes = 0;
    try {
      await for (final chunk in response.timeout(timeout)) {
        if (cancelled()) throw const CloudCancelled();
        bytes += chunk.length;
        if (bytes > expected) throw const CloudTransferException('Video changed during download');
        sink.add(chunk);
        await sink.flush();
      }
    } finally {
      await sink.close();
    }
    if (bytes != expected) throw const CloudTransferException('Incomplete video download');
  }

  void close() => _client.close(force: true);
}

class GoogleDriveProvider implements CloudStorageProvider {
  GoogleDriveProvider(this.account, this._transport);

  static const providerId = 'google-drive';
  static const _fields = 'id,name,mimeType,size,version,createdTime,parents,'
      'sha256Checksum,md5Checksum,appProperties,trashed,ownedByMe,capabilities(canDownload)';
  static const _chunk = 4 * 1024 * 1024;

  @override
  final CloudAccount account;
  final DriveTransport _transport;

  static Uri api(String path, [Map<String, String>? query]) =>
      Uri.https('www.googleapis.com', '/drive/v3/$path', query);

  static Future<CloudAccount> identify(DriveTransport transport) async {
    final response = await transport.request('GET', api('about', {'fields': 'user(permissionId,emailAddress,displayName)'}));
    _require(response);
    final user = Map<String, dynamic>.from(response.json['user'] as Map);
    final id = user['permissionId'] as String?;
    final email = user['emailAddress'] as String?;
    if (id == null || id.isEmpty || email == null || email.isEmpty) {
      throw const CloudTransferException('Google account identity unavailable');
    }
    return CloudAccount(
      source: StorageSourceId(provider: providerId, account: id),
      email: email,
      name: (user['displayName'] as String?) ?? email,
    );
  }

  static Future<GoogleDriveProvider> connect({CloudAccount? account, bool interactive = false}) async {
    final token = await GoogleDriveAuth().authorize(email: account?.email, interactive: interactive);
    final transport = DriveTransport(token);
    try {
      final identity = await identify(transport);
      if (account != null && identity.source != account.source) {
        throw const CloudAuthorizationRequired();
      }
      transport.renew = (expired) async {
        try {
          final auth = GoogleDriveAuth();
          await auth.clearToken(expired);
          final renewed = await auth.authorize(email: identity.email);
          final check = DriveTransport(renewed);
          try {
            if ((await identify(check)).source != identity.source) {
              throw const CloudAuthorizationRequired();
            }
            return renewed;
          } finally {
            check.close();
          }
        } catch (_) {
          throw const CloudAuthorizationRequired();
        }
      };
      return GoogleDriveProvider(identity, transport);
    } catch (_) {
      transport.close();
      rethrow;
    }
  }

  static void _require(DriveResponse response) {
    if (response.status >= 200 && response.status < 300) return;
    if (response.status == 401) throw const CloudAuthorizationRequired();
    // Never expose arbitrary API response bodies to the UI.
    final reason = errorReason(response);
    if (reason == 'storageQuotaExceeded') {
      throw CloudTransferException(
        'Your Google storage is full. Free some space before saving compressed copies, then resume.',
        status: response.status,
      );
    }
    if (response.status == 429 || reason == 'rateLimitExceeded' ||
        reason == 'userRateLimitExceeded' || reason == 'downloadQuotaExceeded') {
      throw CloudTransferException(
        'Google Drive has temporarily limited transfers. Try resuming later.',
        status: response.status,
      );
    }
    throw CloudTransferException('Google Drive request failed (${response.status})', status: response.status);
  }

  static String? errorReason(DriveResponse response) {
    try {
      final error = response.json['error'];
      if (error is Map && error['errors'] is List) {
        for (final entry in error['errors'] as List) {
          if (entry is Map && entry['reason'] is String) return entry['reason'] as String;
        }
      }
    } catch (_) {
      // A proxy or network failure may return a non-JSON response.
    }
    return null;
  }

  CloudVideo? _parse(Map<String, dynamic> data) {
    final mime = data['mimeType'] as String? ?? '';
    final version = data['version']?.toString();
    final bytes = int.tryParse(data['size']?.toString() ?? '');
    final parents = data['parents'] as List? ?? [];
    if (!mime.startsWith('video/') || version == null || bytes == null ||
        bytes <= 0 || data['trashed'] == true || parents.isEmpty) return null;
    final properties = data['appProperties'] as Map? ?? {};
    return CloudVideo(
      source: account.source,
      id: data['id'] as String,
      name: data['name'] as String,
      createdAt: DateTime.tryParse(data['createdTime']?.toString() ?? '') ?? DateTime.utc(1970),
      originalBytes: bytes,
      revision: version,
      parentId: parents.first as String,
      mimeType: mime,
      sha256: data['sha256Checksum'] as String?,
      md5: data['md5Checksum'] as String?,
      isSqueezed: properties['squeezeOutput'] == 'true',
    );
  }

  /// Only metadata for the exact Picker-returned ID is requested.
  @override
  Future<CloudVideo?> selectedVideo(String id) async {
    final metadata = await _metadata(id);
    if (metadata == null || metadata['id'] != id || metadata['ownedByMe'] != true ||
        (metadata['capabilities'] as Map?)?['canDownload'] != true) return null;
    final video = _parse(metadata);
    return video == null || video.isSqueezed ||
        (video.sha256 == null && video.md5 == null) ? null : video;
  }

  static Future<List<String>> pickVideos(CloudAccount account) async {
    final picked = await GoogleDriveAuth().pick(account.email);
    if (picked == null) return [];
    final transport = DriveTransport(picked.token);
    try {
      if ((await identify(transport)).source != account.source) {
        throw const CloudAuthorizationRequired();
      }
      return picked.ids;
    } finally {
      transport.close();
    }
  }

  static Future<StorageFolder?> pickOutputFolder(CloudAccount account) async {
    final picked = await GoogleDriveAuth().pick(account.email, folder: true);
    if (picked == null) return null;
    final transport = DriveTransport(picked.token);
    try {
      if ((await identify(transport)).source != account.source) {
        throw const CloudAuthorizationRequired();
      }
      if (picked.ids.length != 1) throw const CloudTransferException('Choose one destination folder');
      final id = picked.ids.single;
      final response = await transport.request('GET', api('files/${Uri.encodeComponent(id)}', {
        'fields': 'id,name,mimeType,trashed,ownedByMe,capabilities(canAddChildren)',
      }));
      _require(response);
      final data = response.json;
      if (data['id'] != id || data['mimeType'] != 'application/vnd.google-apps.folder' ||
          data['trashed'] == true || data['ownedByMe'] != true ||
          (data['capabilities'] as Map?)?['canAddChildren'] != true) {
        throw const CloudTransferException('Choose a writable folder you own');
      }
      return StorageFolder(id: id, name: data['name'] as String);
    } finally {
      transport.close();
    }
  }

  Future<Map<String, dynamic>?> _metadata(String id) async {
    final response = await _transport.request('GET', api('files/${Uri.encodeComponent(id)}', {'fields': _fields}));
    if (response.status == 404) return null;
    _require(response);
    final data = response.json;
    if (data['id'] != id) throw const CloudTransferException('Unexpected Drive file identity');
    return data;
  }

  @override
  Future<CloudVideo?> video(String id) async {
    final metadata = await _metadata(id);
    return metadata == null ? null : _parse(metadata);
  }

  @override
  Future<CloudQuota> quota() async {
    final response = await _transport.request('GET', api('about', {'fields': 'storageQuota(usage,limit)'}));
    _require(response);
    final quota = response.json['storageQuota'] as Map? ?? {};
    final usage = int.tryParse(quota['usage']?.toString() ?? '');
    final limit = int.tryParse(quota['limit']?.toString() ?? '');
    if (usage == null || usage < 0 || (limit != null && limit < 0)) {
      throw const CloudTransferException('Google storage usage unavailable');
    }
    return CloudQuota(used: usage, limit: limit);
  }

  @override
  Future<void> download(CloudVideo source, File destination, IsCancelled cancelled) async {
    if (source.source != account.source || (source.sha256 == null && source.md5 == null)) {
      throw const CloudTransferException('Drive video cannot be verified');
    }
    await _transport.download(api('files/${Uri.encodeComponent(source.id)}', {'alt': 'media'}), destination, source.originalBytes, cancelled);
    final digest = source.sha256 != null
        ? (await sha256.bind(destination.openRead()).first).toString()
        : (await md5.bind(destination.openRead()).first).toString();
    if (digest != (source.sha256 ?? source.md5)) {
      throw const CloudTransferException('Downloaded video checksum did not match');
    }
    final current = await video(source.id);
    if (current?.revision != source.revision) {
      throw const CloudTransferException('Original video changed');
    }
  }

  @override
  Future<String> reserveOutputId({CloudVideo? source, String? outputFolderId}) async {
    final response = await _transport.request('GET', api('files/generateIds', {'count': '1', 'space': 'drive'}));
    _require(response);
    return (response.json['ids'] as List).single as String;
  }

  static String copyName(String name) {
    final ext = p.extension(name);
    return '${p.basenameWithoutExtension(name)}_squeezed$ext';
  }

  static int acknowledgedBytes(String? range, int total) {
    if (range == null) return 0;
    final match = RegExp(r'^bytes=0-(\d+)$').firstMatch(range);
    final end = match == null ? null : int.tryParse(match.group(1)!);
    if (end == null || end < 0 || end >= total) {
      throw const CloudTransferException('Invalid Drive upload range');
    }
    return end + 1;
  }

  @override
  Future<void> uploadCopy({
    required CloudVideo source,
    required String outputId,
    required File file,
    required IsCancelled cancelled,
    String? outputFolderId,
  }) async {
    if (source.source != account.source || outputId == source.id) {
      throw const CloudTransferException('Invalid copy destination');
    }
    final total = await file.length();
    if (total <= 0 || total >= source.originalBytes) {
      throw const CloudTransferException('Output does not save space');
    }
    final current = await video(source.id);
    if (current?.revision != source.revision || current?.parentId != source.parentId) {
      throw const CloudTransferException('Original video changed');
    }
    if (cancelled()) throw const CloudCancelled();
    // A folder selected earlier may have since been removed or shared.
    if (outputFolderId != null) {
      final folder = await _transport.request('GET', api('files/${Uri.encodeComponent(outputFolderId)}', {
        'fields': 'id,mimeType,trashed,ownedByMe,capabilities(canAddChildren)',
      }));
      _require(folder);
      final data = folder.json;
      if (data['id'] != outputFolderId ||
          data['mimeType'] != 'application/vnd.google-apps.folder' ||
          data['trashed'] == true || data['ownedByMe'] != true ||
          (data['capabilities'] as Map?)?['canAddChildren'] != true) {
        throw const CloudTransferException('The selected destination folder is no longer writable');
      }
    }
    if (cancelled()) throw const CloudCancelled();
    final response = await _transport.request('POST',
      Uri.https('www.googleapis.com', '/upload/drive/v3/files', {
        'uploadType': 'resumable', 'fields': 'id,size,sha256Checksum,md5Checksum',
      }),
      headers: {
        HttpHeaders.contentTypeHeader: 'application/json; charset=UTF-8',
        'X-Upload-Content-Type': source.mimeType,
        'X-Upload-Content-Length': '$total',
      },
      body: utf8.encode(jsonEncode({
        'id': outputId,
        'name': copyName(source.name),
        // drive.file does not grant access to the original parent folder.
        if (outputFolderId != null) 'parents': [outputFolderId],
        'mimeType': source.mimeType,
        'appProperties': {'squeezeOutput': 'true'},
      })),
    );
    _require(response);
    final session = Uri.tryParse(response.headers['location'] ?? '');
    if (session == null || !DriveTransport.trusted(session)) {
      throw const CloudTransferException('Drive did not return a trusted upload session');
    }
    var offset = 0;
    var retries = 0;
    final reader = await file.open();
    try {
      while (offset < total) {
        if (cancelled()) throw const CloudCancelled();
        await reader.setPosition(offset);
        final data = await reader.read(math.min(_chunk, total - offset));
        if (data.isEmpty) throw const CloudTransferException('Staged output changed');
        DriveResponse result;
        try {
          result = await _transport.request('PUT', session, headers: {
            HttpHeaders.contentTypeHeader: source.mimeType,
            'Content-Range': 'bytes $offset-${offset + data.length - 1}/$total',
          }, body: data);
          if (result.status >= 500 || result.status == 429) throw const SocketException('Retry upload');
        } on Exception catch (error) {
          if (error is CloudAuthorizationRequired || cancelled() || ++retries > 3) rethrow;
          await Future<void>.delayed(Duration(seconds: retries * 2));
          result = await _transport.request('PUT', session, headers: {'Content-Range': 'bytes */$total'}, body: const []);
        }
        if (result.status == 200 || result.status == 201) {
          if (result.json['id'] != outputId) throw const CloudTransferException('Unexpected Drive output identity');
          return;
        }
        if (result.status != 308) {
          _require(result);
          throw const CloudTransferException('Unexpected upload response');
        }
        final next = acknowledgedBytes(result.headers['range'], total);
        if (next <= offset) {
          if (++retries > 3) throw const CloudTransferException('Upload made no progress');
        } else {
          retries = 0;
        }
        offset = next;
      }
    } finally {
      await reader.close();
    }
    throw const CloudTransferException('Drive upload completion not confirmed');
  }

  @override
  Future<bool> verifyCopy(String id, int bytes, String digest, File? local) async {
    final metadata = await _metadata(id);
    if (metadata == null || metadata['trashed'] == true ||
        (metadata['appProperties'] as Map?)?['squeezeOutput'] != 'true' ||
        int.tryParse(metadata['size']?.toString() ?? '') != bytes) return false;
    final remoteSha = metadata['sha256Checksum'] as String?;
    if (remoteSha != null) return remoteSha == digest;
    final remoteMd5 = metadata['md5Checksum'] as String?;
    if (remoteMd5 == null || local == null || !await local.exists()) return false;
    if ((await sha256.bind(local.openRead()).first).toString() != digest) return false;
    return (await md5.bind(local.openRead()).first).toString() == remoteMd5;
  }

  @override
  void close() => _transport.close();
}
