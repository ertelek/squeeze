import 'dart:convert';
import 'dart:io';
import '../services/cloud_network_gate.dart';
import '../services/google_drive_auth.dart';
import 'cloud_storage_provider.dart';

class CloudHttpResponse {
  const CloudHttpResponse(this.status, this.headers, this.body);
  final int status;
  final Map<String, String> headers;
  final String body;
  Map<String, dynamic> get json => Map<String, dynamic>.from(jsonDecode(body) as Map);
}

class CloudHttp {
  CloudHttp(this.token, this.bearerHosts);
  String token;
  final Set<String> bearerHosts;
  Future<String> Function()? renew;
  final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  static const timeout = Duration(seconds: 45);
  static bool safeHttps(Uri uri) => uri.scheme == 'https' && uri.port == 443 &&
      uri.host.isNotEmpty && uri.userInfo.isEmpty;

  Future<HttpClientRequest> _open(String method, Uri uri, bool bearer,
      Map<String, String> headers) async {
    if (!safeHttps(uri) || (bearer && !bearerHosts.contains(uri.host))) {
      throw const CloudTransferException('Untrusted cloud endpoint');
    }
    await CloudNetworkGate.beforeRequest();
    final request = await _client.openUrl(method, uri).timeout(timeout);
    request.followRedirects = false;
    request.persistentConnection = false;
    if (bearer) request.headers.set('Authorization', 'Bearer $token');
    headers.forEach((key, value) => request.headers.set(key, value));
    return request;
  }

  Future<CloudHttpResponse> request(String method, Uri uri, {
    bool bearer = true, Map<String, String> headers = const {},
    List<int>? body, bool retryAuth = true,
  }) async {
    final request = await _open(method, uri, bearer, headers);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    } else if (['POST', 'PUT', 'PATCH'].contains(method)) {
      request.contentLength = 0;
    }
    final response = await request.close().timeout(timeout);
    final responseHeaders = <String, String>{};
    response.headers.forEach((key, values) => responseHeaders[key] = values.join(','));
    final text = await utf8.decoder.bind(response.timeout(timeout)).join();
    if (response.statusCode == 401 && bearer) {
      if (!retryAuth || renew == null) throw const CloudAuthorizationRequired();
      token = await renew!();
      return this.request(method, uri, bearer: bearer, headers: headers, body: body, retryAuth: false);
    }
    return CloudHttpResponse(response.statusCode, responseHeaders, text);
  }

  Future<void> download(String method, Uri uri, File file, int bytes,
      IsCancelled cancelled, {bool bearer = true,
      Map<String, String> headers = const {}, bool retryAuth = true}) async {
    final request = await _open(method, uri, bearer, headers);
    if (method == 'POST') request.contentLength = 0;
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) {
      await response.drain<void>().timeout(timeout);
      if (response.statusCode == 401 && bearer) {
        if (!retryAuth || renew == null) throw const CloudAuthorizationRequired();
        token = await renew!();
        return download(method, uri, file, bytes, cancelled,
          bearer: bearer, headers: headers, retryAuth: false);
      }
      throw CloudTransferException('Could not download video', status: response.statusCode);
    }
    final sink = file.openWrite();
    var count = 0;
    try {
      await for (final chunk in response.timeout(timeout)) {
        if (cancelled()) throw const CloudCancelled();
        count += chunk.length;
        if (count > bytes) throw const CloudTransferException('Video changed during download');
        sink.add(chunk);
        await sink.flush();
      }
    } finally { await sink.close(); }
    if (count != bytes) throw const CloudTransferException('Download incomplete');
  }

  static Map<String, dynamic> require(CloudHttpResponse response) {
    if (response.status >= 200 && response.status < 300) return response.json;
    if (response.status == 401) throw const CloudAuthorizationRequired();
    if (response.status == 409 || response.status == 412) {
      throw CloudTransferException('The cloud file has changed. Choose it again.', status: response.status);
    }
    if (response.status == 429 || response.status >= 500) {
      throw CloudTransferException('Cloud service is busy. Try again later.', status: response.status);
    }
    throw CloudTransferException('Cloud request failed (' + response.status.toString() + ')', status: response.status);
  }
  void close() => _client.close(force: true);
}
