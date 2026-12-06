import 'dart:convert';
import 'dart:io';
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

class DropboxProvider implements BrowsableCloudProvider, RevisionReplacementProvider, VersionedCleanupProvider {
  DropboxProvider(this.account, this._http);
  static const providerId = 'dropbox';
  static const config = CloudOAuthConfig.dropbox;
  @override
  final CloudAccount account;
  final CloudHttp _http;
  @override
  StorageFolder get root => const StorageFolder(id: '', name: 'Dropbox');
  static CloudHttp _transport(String token) =>
      CloudHttp(token, {'api.dropboxapi.com', 'content.dropboxapi.com'});
  static Uri _api(String route, {bool content = false}) =>
      Uri.https(content ? 'content.dropboxapi.com' : 'api.dropboxapi.com', '/2/' + route);

  static Future<Map<String, dynamic>> _rpc(CloudHttp http, String route,
      Map<String, dynamic>? args) async => CloudHttp.require(await http.request(
    'POST', _api(route), headers: {'Content-Type': 'application/json'},
    body: utf8.encode(jsonEncode(args)),
  ));
  static Future<CloudAccount> _identity(CloudHttp http) async {
    final data = await _rpc(http, 'users/get_current_account', null);
    final id = data['account_id'] as String?;
    final email = data['email'] as String?;
    if (id == null || id.isEmpty || email == null) throw const CloudAuthorizationRequired();
    return CloudAccount(source: StorageSourceId(provider: providerId, account: id),
      email: email, name: (data['name'] as Map?)?['display_name'] as String? ?? email);
  }
  static Future<DropboxProvider> connect({CloudAccount? account, bool interactive = false}) async {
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
      return DropboxProvider(identity, http);
    } catch (_) { http.close(); rethrow; }
  }
  static const _extensions = {'mp4','mov','mkv','avi','webm','3gp','3g2','mpeg','mpg','m4v','wmv','mts','m2ts','flv'};
  CloudVideo? _parse(Map<String, dynamic> data) {
    if (data['.tag'] != 'file' && data['.tag'] != null) return null;
    if (data['sharing_info'] != null) return null;
    final name = data['name'] as String?;
    final id = data['id'] as String?;
    final revision = data['rev'] as String?;
    final path = data['path_lower'] as String?;
    final hash = data['content_hash'] as String?;
    final size = data['size'] as int?;
    if (name == null || id == null || revision == null || path == null || hash == null ||
        size == null || size <= 0 ||
        !_extensions.contains(p.extension(name).toLowerCase().replaceFirst('.', ''))) return null;
    return CloudVideo(source: account.source, id: id, name: name,
      createdAt: DateTime.tryParse(data['client_modified']?.toString() ?? '') ?? DateTime.utc(1970),
      originalBytes: size, revision: revision, parentId: p.posix.dirname(path),
      path: path, mimeType: 'application/octet-stream', providerHash: hash,
      isSqueezed: name.contains('_squeezed_'));
  }

  Future<Map<String, dynamic>?> _metadata(String id) async {
    final response = await _http.request('POST', _api('files/get_metadata'),
      headers: {'Content-Type': 'application/json'}, body: utf8.encode(jsonEncode({'path': id})));
    if (response.status == 409 && response.body.contains('not_found')) return null;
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
    var data = await _rpc(_http, 'files/list_folder', {'path': folderId, 'recursive': false});
    final seen = <String>{};
    while (true) {
      for (final raw in data['entries'] as List? ?? []) {
        final entry = Map<String, dynamic>.from(raw as Map);
        if (entry['.tag'] == 'folder') {
          folders.add(StorageFolder(id: entry['id'] as String, name: entry['name'] as String));
        } else {
          final video = _parse(entry);
          if (video != null && !video.isSqueezed) videos.add(video);
        }
      }
      if (data['has_more'] != true) break;
      final cursor = data['cursor'] as String;
      if (!seen.add(cursor)) throw const CloudTransferException('Folder listing repeated');
      data = await _rpc(_http, 'files/list_folder/continue', {'cursor': cursor});
    }
    folders.sort((a,b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    videos.sort((a,b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return CloudFolderContents(folders, videos);
  }
  @override
  Future<CloudQuota> quota() async {
    final data = await _rpc(_http, 'users/get_space_usage', null);
    final allocation = data['allocation'] as Map?;
    return CloudQuota(used: data['used'] as int, limit: allocation?['allocated'] as int?);
  }
  @override
  Future<void> download(CloudVideo video, File destination, IsCancelled cancelled) async {
    if (video.source != account.source || video.providerHash == null) throw const CloudTransferException('Video cannot be verified');
    await _http.download('POST', _api('files/download', content: true), destination,
      video.originalBytes, cancelled, headers: {'Dropbox-API-Arg': jsonEncode({'path': video.id})});
    if (await CloudHashes.dropbox(destination) != video.providerHash ||
        (await this.video(video.id))?.revision != video.revision) {
      throw const CloudTransferException('Video changed during download');
    }
  }
  @override
  Future<String> reserveOutputId({CloudVideo? source, String? outputFolderId}) async {
    if (source == null || source.source != account.source || source.path == null) throw const CloudTransferException('Choose a video first');
    final key = sha256.convert(utf8.encode(source.id + ':' + source.revision!)).toString().substring(0, 16);
    final name = p.basenameWithoutExtension(source.name) + '_squeezed_' + key + p.extension(source.name);
    final parent = p.posix.dirname(source.path!);
    return (parent == '/' ? '' : parent) + '/' + name;
  }
  Future<Map<String, dynamic>> _chunk(String route, Map<String,dynamic> args, List<int> bytes) async =>
    CloudHttp.require(await _http.request('POST', _api(route, content: true),
      headers: {'Content-Type': 'application/octet-stream', 'Dropbox-API-Arg': jsonEncode(args)}, body: bytes));

  static Map<String, dynamic> commitArgs(String path, String? revision) => {
    'path': path,
    'mode': revision == null ? 'add' : {'.tag': 'update', 'update': revision},
    'autorename': false, 'strict_conflict': true, 'mute': false,
  };
  Future<void> _upload(CloudVideo source, String destination, File file,
      IsCancelled cancelled, {required bool replace}) async {
    if (source.source != account.source || source.path == null || source.revision == null) throw const CloudTransferException('Video cannot be updated');
    final total = await file.length();
    if (total <= 0 || total >= source.originalBytes) throw const CloudTransferException('Output is not smaller');
    final current = await video(source.id);
    if (current?.revision != source.revision || current?.path != source.path) throw const CloudTransferException('Original video changed');
    if (cancelled()) throw const CloudCancelled();
    final hash = await CloudHashes.dropbox(file);
    final commit = commitArgs(destination, replace ? source.revision : null);
    final reader = await file.open();
    try {
      final session = await _chunk('files/upload_session/start', {'close': false}, const []);
      final id = session['session_id'] as String;
      var offset = 0;
      while (offset < total) {
        if (cancelled()) throw const CloudCancelled();
        final bytes = await reader.read(CloudHashes.blockSize);
        if (bytes.isEmpty || offset + bytes.length > total) throw const CloudTransferException('Output changed');
        final cursor = {'session_id': id, 'offset': offset};
        if (offset + bytes.length == total) {
          if (cancelled()) throw const CloudCancelled();
          final result = await _chunk('files/upload_session/finish', {'cursor': cursor, 'commit': commit}, bytes);
          if ((replace && result['id'] != source.id) || result['content_hash'] != hash || result['size'] != total) {
            throw const CloudTransferException('Cloud upload needs review');
          }
        } else {
          final response = await _http.request('POST', _api('files/upload_session/append_v2', content: true),
            headers: {'Content-Type': 'application/octet-stream',
              'Dropbox-API-Arg': jsonEncode({'cursor': cursor, 'close': false})}, body: bytes);
          if (response.status != 200) CloudHttp.require(response);
        }
        offset += bytes.length;
      }
    } finally { await reader.close(); }
  }
  @override
  Future<void> uploadCopy({required CloudVideo source, required String outputId,
      required File file, required IsCancelled cancelled, String? outputFolderId}) async {
    if (outputId != await reserveOutputId(source: source)) throw const CloudTransferException('Invalid copy destination');
    await _upload(source, outputId, file, cancelled, replace: false);
  }
  @override
  Future<void> replace({required CloudVideo source, required File file, required IsCancelled cancelled}) =>
      _upload(source, source.path!, file, cancelled, replace: true);
  @override
  Future<bool> verifyCopy(String id, int bytes, String sha256, File? local) async {
    final data = await _metadata(id);
    if (data == null || data['size'] != bytes || local == null ||
        !await FileIntegrity.matches(local, bytes, sha256)) return false;
    return data['content_hash'] == await CloudHashes.dropbox(local);
  }
  @override
  Future<Uri?> reviewUrl(String id) async {
    final metadata = await _metadata(id);
    final path = metadata?['path_display'] as String?;
    if (path == null) return null;
    return Uri.https('www.dropbox.com', '/home' +
        (p.posix.dirname(path) == '/' ? '' : p.posix.dirname(path)),
        {'preview': p.posix.basename(path)});
  }

  @override
  Future<void> trashOriginal(String id, String revision) async {
    final source = await selectedVideo(id);
    if (source == null || source.revision != revision) {
      throw const CloudTransferException('Original video changed');
    }
    await _rpc(_http, 'files/delete_v2', {'path': id, 'parent_rev': revision});
  }

  @override
  void close() => _http.close();
}
