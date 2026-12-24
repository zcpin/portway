import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 最小 WebDAV 客户端：只使用 PROPFIND / MKCOL / GET / PUT / DELETE。
///
/// 远端文件索引由 `manifest.json` 维护，因此不依赖各服务器差异较大的
/// PROPFIND 多状态 XML 路径编码；连接测试仅用 Depth:0 的状态码。
class WebDavClient {
  WebDavClient({
    required this.baseUrl,
    required this.remoteDir,
    required this.username,
    required this.password,
    this.userAgent = 'Portway/1.0',
    this.connectionTimeout = const Duration(seconds: 15),
    this.timeout = const Duration(seconds: 45),
  });

  final String baseUrl;
  final String remoteDir;
  final String username;
  final String password;
  final String userAgent;
  final Duration connectionTimeout;
  final Duration timeout;

  String get _auth => 'Basic ${base64Encode(utf8.encode('$username:$password'))}';

  Uri _uri(String relativePath, {bool fromRoot = false}) {
    final root = Uri.parse(baseUrl);
    final segments = <String>[
      if (!fromRoot && remoteDir.isNotEmpty)
        for (final part in remoteDir.split('/'))
          if (part.isNotEmpty) part,
      if (relativePath.isNotEmpty)
        for (final part in relativePath.split('/'))
          if (part.isNotEmpty) part,
    ];
    for (final part in segments) {
      if (part == '.' || part == '..' || part.contains('\\')) {
        throw const FormatException('WebDAV 路径不合法');
      }
    }
    final path = '${root.path.replaceAll(RegExp(r'/+$'), '')}/${segments.join('/')}';
    return root.replace(path: path);
  }

  Future<_Response> _send(
    String method,
    String relativePath, {
    List<int>? body,
    String? depth,
    bool fromRoot = false,
  }) =>
      _sendUri(method, _uri(relativePath, fromRoot: fromRoot),
          body: body, depth: depth);

  Future<_Response> _sendUri(
    String method,
    Uri uri, {
    List<int>? body,
    String? depth,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = connectionTimeout
      ..idleTimeout = timeout;
    try {
      final request =
          await client.openUrl(method, uri).timeout(connectionTimeout);
      request.followRedirects = false;
      request.headers
        ..set('Authorization', _auth)
        ..set('User-Agent', userAgent);
      if (depth != null) request.headers.set('Depth', depth);
      if (body != null) {
        request.headers.contentType = ContentType('application', 'octet-stream');
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close().timeout(timeout);
      final bytes = await response.fold<List<int>>(
        <int>[],
        (prev, chunk) => prev..addAll(chunk),
      );
      return _Response(response.statusCode, bytes);
    } on SocketException catch (error) {
      throw Exception('无法连接 WebDAV 服务器：${error.message}');
    } on TimeoutException {
      throw Exception('WebDAV 请求超时，请检查地址与网络');
    } finally {
      client.close(force: true);
    }
  }

  void _checkStatus(int status, String action) {
    if (status == 401 || status == 403) {
      throw Exception('WebDAV 认证失败（HTTP $status），请检查账号与应用密码');
    }
    if (status >= 300 && status < 400) {
      throw Exception('WebDAV 返回重定向（HTTP $status），请检查服务器地址');
    }
    if (status >= 400 && status != 404 && status != 405) {
      throw Exception('WebDAV $action 失败（HTTP $status）');
    }
  }

  /// 检查远端目录是否存在并验证凭据。
  Future<void> checkConnection() async {
    final response = await _send('PROPFIND', '', depth: '0');
    _checkStatus(response.status, '连接测试');
    if (response.status == 404) {
      throw Exception('远端目录不存在，请先创建目录或点击「初始化远端目录」');
    }
  }

  /// 创建远端根目录及所需子目录（已存在时忽略）。
  Future<void> ensureDirectories() async {
    var current = '';
    for (final part in remoteDir.split('/').where((p) => p.isNotEmpty)) {
      current = current.isEmpty ? part : '$current/$part';
      final response = await _send('MKCOL', current, fromRoot: true);
      _checkStatus(response.status, '创建远端目录');
      if (response.status == 404) {
        throw Exception('远端父目录不存在，请先在服务器上创建上级目录');
      }
    }
    for (final dir in ['frp', 'frp/clients', 'workspaces']) {
      final response = await _send('MKCOL', dir);
      _checkStatus(response.status, '创建远端目录');
      if (response.status == 404) {
        throw Exception('远端目录不存在，请先初始化远端目录');
      }
    }
  }

  Future<List<int>?> getFile(String relativePath) async {
    final response = await _send('GET', relativePath);
    _checkStatus(response.status, '读取 $relativePath');
    return response.status == 200 ? response.body : null;
  }

  Future<void> putFile(String relativePath, List<int> bytes) async {
    final response = await _send('PUT', relativePath, body: bytes);
    _checkStatus(response.status, '写入 $relativePath');
    if (response.status == 404) {
      throw Exception('远端目录不存在，请先初始化远端目录');
    }
  }

  Future<void> deleteFile(String relativePath) async {
    final response = await _send('DELETE', relativePath);
    _checkStatus(response.status, '删除 $relativePath');
  }
}

class _Response {
  const _Response(this.status, this.body);
  final int status;
  final List<int> body;
}
