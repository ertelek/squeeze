import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import '../models/cloud_account.dart';
import '../services/cloud_oauth.dart';
import '../services/file_integrity.dart';
import '../services/google_drive_auth.dart';
import 'cloud_hashes.dart';
import 'cloud_http.dart';
import 'cloud_storage_provider.dart';
import 'storage_provider.dart';

class OneDriveProvider implements BrowsableCloudProvider, VersionedCleanupProvider {
  OneDriveProvider(this.account, this._http);
  static const providerId = 'onedrive';
  static const config = CloudOAuthConfig.oneDrive;
  @override
  final CloudAccount account;
  final CloudHttp _http;
  static const _host = 'graph.microsoft.com';
  static const _prefix = '/v1.0/me/drive';
  static const _fields = 'id,name,size,createdDateTime,eTag,parentReference,file,folder,remoteItem,deleted,webUrl';
  static const _chunk = 320 * 1024 * 10;
  @override
  StorageFolder get root => const StorageFolder(id: 'root', name: 'OneDrive');

  static Uri _api(String path, [Map<String, String>? query]) =>
      Uri.https(_host, '/v1.0/' + path, query);
  static CloudHttp _transport(String token) => CloudHttp(token, {_host});
  static Future<CloudAccount> _identity(CloudHttp http) async {
    final drive = CloudHttp.require(await http.request('GET', _api('me/drive', {'\$select': 'id'})));
    final me = CloudHttp.require(await http.request('GET', _api('me', {'\$select': 'displayName,mail,userPrincipalName'})));
    final id = drive['id'] as String?;
    final email = (me['mail'] ?? me['userPrincipalName']) as String?;
    if (id == null || id.isEmpty || email == null) throw const CloudAuthorizationRequired();
    return CloudAccount(source: StorageSourceId(provider: providerId, account: id),
      email: email, name: me['displayName'] as String? ?? email);
  }
  static Future<OneDriveProvider> connect({CloudAccount? account, bool interactive = false}) async {
    final token = interactive ? await CloudOAuth.authorize(config)
        : await CloudOAuth.renew(config, account!);
    final http = _transport(token.access);
    try {
      final identity = await _identity(http);
      if (account != null && identity.source != account.source) throw const CloudAuthorizationRequired();
      await CloudOAuth.save(identity, token);
      http.renew = () async {
        final next = await CloudOAuth.renew(config, identity);
        final check = _transport(next.access);
        try {
          if ((await _identity(check)).source != identity.source) throw const CloudAuthorizationRequired();
          await CloudOAuth.save(identity, next);
          return next.access;
        } finally { check.close(); }
      };
      return OneDriveProvider(identity, http);
    } catch (_) { http.close(); rethrow; }
  }

  static String? _hash(Map<String, dynamic> data) {
    final hashes = (data['file'] as Map?)?['hashes'] as Map?;
    if (hashes == null) return null;
    for (final entry in {'sha256Hash':'sha256','sha1Hash':'sha1','quickXorHash':'quickxor'}.entries) {
      final value = hashes[entry.key] as String?;
      if (value != null && value.isNotEmpty) {
        return entry.value + ':' + (entry.value == 'quickxor' ? value : value.toLowerCase());
      }
    }
    return null;
  }

  bool _ownDrive(Map<String, dynamic> data) =>
      data['remoteItem'] == null && data['deleted'] == null &&
      (data['parentReference'] as Map?)?['driveId'] == account.source.account;

  CloudVideo? _parse(Map<String, dynamic> data) {
    final mime = (data['file'] as Map?)?['mimeType'] as String?;
    final id = data['id'] as String?;
    final name = data['name'] as String?;
    final revision = data['eTag'] as String?;
    final parent = (data['parentReference'] as Map?)?['id'] as String?;
    final bytes = data['size'] as int?;
    final hash = _hash(data);
    if (!_ownDrive(data) || mime == null || !mime.startsWith('video/') ||
        id == null || name == null || revision == null || parent == null ||
        bytes == null || bytes <= 0 || hash == null) return null;
    return CloudVideo(source: account.source, id: id, name: name,
      createdAt: DateTime.tryParse(data['createdDateTime']?.toString() ?? '') ?? DateTime.utc(1970),
      originalBytes: bytes, revision: revision, parentId: parent,
      mimeType: mime, providerHash: hash, isSqueezed: name.contains('_squeezed_'));
  }

  static String _itemPath(String id) =>
      id == 'root' ? 'me/drive/root' : 'me/drive/items/' + Uri.encodeComponent(id);
  static String copyIdentity(String parent, String name) =>
      'copy:' + base64Url.encode(utf8.encode(jsonEncode([parent, name])));
  static String _path(String id) {
    if (!id.startsWith('copy:')) return _itemPath(id);
    final parts = jsonDecode(utf8.decode(base64Url.decode(id.substring(5)))) as List;
    if (parts.length != 2 || parts[0] is! String || parts[1] is! String) {
      throw const CloudTransferException('Invalid copy destination');
    }
    final name = parts[1] as String;
    if (name.isEmpty || name.contains('/') || name.contains('\\') || name == '.' || name == '..') {
      throw const CloudTransferException('Invalid copy name');
    }
    return _itemPath(parts[0] as String) + ':/' + Uri.encodeComponent(name) + ':';
  }
  // Uri.parse is used because _path already percent-encodes each segment.
  static Uri _resource(String path, [Map<String,String>? query]) =>
      Uri.parse('https://' + _host + '/v1.0/' + path).replace(queryParameters: query);

  Future<Map<String, dynamic>?> _metadata(String id, {bool downloadUrl = false}) async {
    final response = await _http.request('GET', _resource(_path(id), {
      '\$select': _fields + (downloadUrl ? ',@microsoft.graph.downloadUrl' : ''),
    }));
    if (response.status == 404) return null;
    return CloudHttp.require(response);
  }
  @override
  Future<CloudVideo?> video(String id) async {
    final data = await _metadata(id);
    return data == null ? null : _parse(data);
  }
  @override
  Future<CloudVideo?> selectedVideo(String id) async {
    final item = await video(id);
    return item != null && item.id == id && !item.isSqueezed ? item : null;
  }
  @override
  Future<CloudFolderContents> children(String folderId) async {
    final folders = <StorageFolder>[];
    final videos = <CloudVideo>[];
    Uri? next = _resource(_itemPath(folderId) + '/children', {'\$select': _fields, '\$top': '100'});
    final seen = <String>{};
    while (next != null) {
      if (!CloudHttp.safeHttps(next) || next.host != _host ||
          !next.path.startsWith(_prefix) || !seen.add(next.toString())) {
        throw const CloudTransferException('Invalid folder listing');
      }
      final data = CloudHttp.require(await _http.request('GET', next));
      for (final raw in data['value'] as List? ?? []) {
        final entry = Map<String, dynamic>.from(raw as Map);
        if (!_ownDrive(entry)) continue;
        if (entry['folder'] != null) {
          folders.add(StorageFolder(id: entry['id'] as String, name: entry['name'] as String));
        } else {
          final video = _parse(entry);
          if (video != null && !video.isSqueezed) videos.add(video);
        }
      }
      final url = data['@odata.nextLink'] as String?;
      next = url == null ? null : Uri.parse(url);
    }
    folders.sort((a,b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    videos.sort((a,b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return CloudFolderContents(folders, videos);
  }
  @override
  Future<CloudQuota> quota() async {
    final data = CloudHttp.require(await _http.request('GET', _api('me/drive', {'\$select':'quota'})));
    final q = data['quota'] as Map;
    return CloudQuota(used: q['used'] as int, limit: q['total'] as int?);
  }
  static Future<bool> _matchesHash(File file, String hash) async {
    final separator = hash.indexOf(':');
    if (separator <= 0) return false;
    return await CloudHashes.forFile(file, hash.substring(0, separator)) == hash.substring(separator + 1);
  }
  @override
  Future<void> download(CloudVideo video, File destination, IsCancelled cancelled) async {
    final data = await _metadata(video.id, downloadUrl: true);
    final current = data == null ? null : _parse(data);
    if (video.source != account.source || current?.id != video.id ||
        current?.revision != video.revision || video.providerHash == null) {
      throw const CloudTransferException('Original video changed');
    }
    final uri = Uri.tryParse(data!['@microsoft.graph.downloadUrl'] as String? ?? '');
    if (uri == null || !CloudHttp.safeHttps(uri)) throw const CloudTransferException('Download unavailable');
    // Signed download URLs already authorize the request. Never send a Graph token.
    await _http.download('GET', uri, destination, video.originalBytes, cancelled, bearer: false);
    if (!await _matchesHash(destination, video.providerHash!) ||
        (await this.video(video.id))?.revision != video.revision) {
      throw const CloudTransferException('Video changed during download');
    }
  }
  @override
  Future<String> reserveOutputId({CloudVideo? source, String? outputFolderId}) async {
    if (source == null || source.source != account.source || source.revision == null) {
      throw const CloudTransferException('Choose a video first');
    }
    final key = sha256.convert(utf8.encode(source.id + ':' + source.revision!)).toString().substring(0,16);
    final name = p.basenameWithoutExtension(source.name) + '_squeezed_' + key + p.extension(source.name);
    return copyIdentity(source.parentId, name);
  }
  @override
  Future<void> uploadCopy({required CloudVideo source, required String outputId,
      required File file, required IsCancelled cancelled, String? outputFolderId}) async {
    if (source.source != account.source || outputId != await reserveOutputId(source: source)) {
      throw const CloudTransferException('Invalid copy destination');
    }
    final total = await file.length();
    if (total <= 0 || total >= source.originalBytes) throw const CloudTransferException('Output is not smaller');
    final current = await video(source.id);
    if (current?.revision != source.revision || current?.parentId != source.parentId) {
      throw const CloudTransferException('Original video changed');
    }
    if (cancelled()) throw const CloudCancelled();
    final data = CloudHttp.require(await _http.request('POST',
      _resource(_path(outputId) + '/createUploadSession'),
      headers: {'Content-Type':'application/json'},
      body: utf8.encode(jsonEncode({'item': {'@microsoft.graph.conflictBehavior':'fail'}})),
    ));
    final session = Uri.tryParse(data['uploadUrl'] as String? ?? '');
    if (session == null || !CloudHttp.safeHttps(session)) throw const CloudTransferException('Upload unavailable');
    final reader = await file.open();
    try {
      var offset = 0;
      while (offset < total) {
        if (cancelled()) throw const CloudCancelled();
        final bytes = await reader.read(math.min(_chunk, total - offset));
        if (bytes.isEmpty) throw const CloudTransferException('Output changed');
        final end = offset + bytes.length;
        final response = await _http.request('PUT', session, bearer: false,
          headers: {'Content-Type': 'application/octet-stream',
            'Content-Range': 'bytes ' + offset.toString() + '-' + (end-1).toString() + '/' + total.toString()},
          body: bytes);
        final reply = CloudHttp.require(response);
        if (response.status == 200 || response.status == 201) {
          if (end != total || reply['size'] != total || reply['id'] == null) {
            throw const CloudTransferException('Upload needs review');
          }
          return;
        }
        if (response.status != 202 || end == total) throw const CloudTransferException('Upload incomplete');
        final ranges = reply['nextExpectedRanges'] as List? ?? [];
        if (ranges.isEmpty || !(ranges.first as String).startsWith(end.toString() + '-')) {
          throw const CloudTransferException('Unexpected upload position');
        }
        offset = end;
      }
    } finally { await reader.close(); }
    throw const CloudTransferException('Upload incomplete');
  }
  @override
  Future<bool> verifyCopy(String id, int bytes, String sha256, File? local) async {
    final data = await _metadata(id);
    if (data == null || !_ownDrive(data) || data['size'] != bytes) return false;
    final hash = _hash(data);
    if (hash == null) return false;
    if (hash.startsWith('sha256:')) return hash.substring(7) == sha256;
    return local != null && await FileIntegrity.matches(local, bytes, sha256) &&
        await _matchesHash(local, hash);
  }
  @override
  Future<Uri?> reviewUrl(String id) async {
    final data = await _metadata(id);
    final uri = Uri.tryParse(data?['webUrl'] as String? ?? '');
    return uri != null && CloudHttp.safeHttps(uri) ? uri : null;
  }

  @override
  Future<void> trashOriginal(String id, String revision) async {
    final source = await selectedVideo(id);
    if (source == null || source.revision != revision) {
      throw const CloudTransferException('Original video changed');
    }
    final result = await _http.request('DELETE', _resource(_itemPath(id)),
      headers: {'If-Match': revision});
    if (result.status != 204) CloudHttp.require(result);
  }

  @override
  void close() => _http.close();
}
