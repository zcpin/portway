import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portway/services/webdav_sync/models.dart';
import 'package:portway/services/webdav_sync/sync_service.dart';

/// 内存 WebDAV 服务器，用于验证协议请求、冲突判定与上传/下载闭环。
class _FakeDav {
  _FakeDav(this.baseUrl);
  final String baseUrl;
  final files = <String, List<int>>{};
  final dirs = <String>{};
  final requests = <String, String>{};

  Future<HttpServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final relative = Uri.decodeComponent(
        request.uri.path.replaceFirst(RegExp(r'^/dav/?'), ''),
      );
      requests[request.method] = request.headers.value('user-agent') ?? '';
      if (request.headers.value('authorization') == null) {
        request.response.statusCode = 401;
        await request.response.close();
        return;
      }
      switch (request.method) {
        case 'PROPFIND':
          request.response.statusCode = dirs.contains(relative) ? 207 : 404;
        case 'MKCOL':
          dirs.add(relative);
          request.response.statusCode = 201;
        case 'PUT':
          final body = await request.fold<List<int>>(
            <int>[], (prev, chunk) => prev..addAll(chunk),
          );
          files[relative] = body;
          request.response.statusCode = 201;
        case 'GET':
          final body = files[relative];
          if (body == null) {
            request.response.statusCode = 404;
          } else {
            request.response.statusCode = 200;
            request.response.add(body);
          }
        case 'DELETE':
          files.remove(relative);
          request.response.statusCode = 204;
        default:
          request.response.statusCode = 405;
      }
      await request.response.close();
    });
    return server;
  }
}

WebDavSettings _settings(String url, String remoteDir) => WebDavSettings(
      url: '$url/dav',
      remoteDir: remoteDir,
      username: 'alice',
      password: 'app-pass',
      userAgent: 'PortwayTest/1.0',
      datasets: ['config', 'frp', 'preferences'],
    ).normalize();

Future<File> _write(String path, String content) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  await file.writeAsString(content);
  return file;
}

void main() {
  test('WebDAV 设置校验归一化输入输出', () {
    final valid = WebDavSettings(
      url: 'https://dav.example.com/dav///',
      remoteDir: '/portway/sync/',
      userAgent: 'CustomUA/1.0',
    ).normalize();
    expect(valid.url, 'https://dav.example.com/dav');
    expect(valid.remoteDir, 'portway/sync');

    for (final bad in [
      WebDavSettings(url: 'ftp://dav.example.com'),
      WebDavSettings(url: 'https://user@dav.example.com'),
      WebDavSettings(url: 'https://dav.example.com?x=1'),
      WebDavSettings(url: 'not-a-url'),
      WebDavSettings(remoteDir: '../escape'),
      WebDavSettings(datasets: ['unknown']),
      WebDavSettings(userAgent: ''),
    ]) {
      expect(() => bad.normalize(), throwsA(isA<FormatException>()),
          reason: 'should reject ${bad.toJson()}');
    }
  });

  test('聚合哈希与顺序无关', () {
    final a = WebDavSyncService.aggregateHash({'b': '2', 'a': '1'});
    final b = WebDavSyncService.aggregateHash({'a': '1', 'b': '2'});
    expect(a, isNotNull);
    expect(a, b);
    expect(WebDavSyncService.aggregateHash(const {}), isNull);
  });

  test('WebDAV 上传下载闭环、冲突确认与自定义 UA', () async {
    final dav = _FakeDav('');
    final server = await dav.start();
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}';

    final dirA = await Directory.systemTemp.createTemp('portway-sync-a-');
    final dirB = await Directory.systemTemp.createTemp('portway-sync-b-');
    addTearDown(() async {
      await dirA.delete(recursive: true);
      await dirB.delete(recursive: true);
    });

    await _write('${dirA.path}${Platform.pathSeparator}config.toml',
        'log_level = "info"\n[[tunnels]]\nname = "db"\n');
    await _write('${dirA.path}${Platform.pathSeparator}connection_preferences.json',
        '{"favorites":["db"]}');
    await _write(
        '${dirA.path}${Platform.pathSeparator}frp${Platform.pathSeparator}clients${Platform.pathSeparator}prod.toml',
        'serverAddr = "frps.example.com"\n');

    final serviceA = WebDavSyncService(
      settings: _settings(url, 'portway'),
      paths: SyncPaths(
        baseDir: dirA.path,
        configPath: '${dirA.path}${Platform.pathSeparator}config.toml',
      ),
    );
    await serviceA.initializeRemote();
    await serviceA.testConnection();
    expect(dav.requests['PROPFIND'], 'PortwayTest/1.0');
    await serviceA.loadState();

    final uploadPlan = await serviceA.prepare(SyncAction.upload);
    expect(uploadPlan.entries.length, 3);
    expect(uploadPlan.hasConflicts, isFalse);
    await serviceA.apply(uploadPlan);
    expect(dav.files.containsKey('portway/manifest.json'), isTrue);
    expect(dav.files.containsKey('portway/config.toml'), isTrue);
    expect(dav.files.containsKey('portway/frp/clients/prod.toml'), isTrue);
    expect(dav.files.containsKey('portway/connection_preferences.json'), isTrue);
    expect(dav.requests['PUT'], 'PortwayTest/1.0');

    // 第二台设备下载后应得到完全一致的数据。
    final serviceB = WebDavSyncService(
      settings: _settings(url, 'portway'),
      paths: SyncPaths(
        baseDir: dirB.path,
        configPath: '${dirB.path}${Platform.pathSeparator}config.toml',
      ),
    );
    await serviceB.loadState();
    final downloadPlan = await serviceB.prepare(SyncAction.download);
    expect(downloadPlan.entries.length, 3);
    await serviceB.apply(downloadPlan);
    expect(
      await File('${dirB.path}${Platform.pathSeparator}config.toml').readAsString(),
      contains('name = "db"'),
    );
    expect(
      await File(
        '${dirB.path}${Platform.pathSeparator}frp${Platform.pathSeparator}clients${Platform.pathSeparator}prod.toml',
      ).readAsString(),
      contains('frps.example.com'),
    );

    // 两侧同时修改 config.toml：必须标记为冲突，按用户选择下载覆盖本地。
    await _write('${dirB.path}${Platform.pathSeparator}config.toml',
        'log_level = "warn"\n');
    final remoteUpload = await serviceB.prepare(SyncAction.upload);
    await serviceB.apply(remoteUpload);
    await _write('${dirA.path}${Platform.pathSeparator}config.toml',
        'log_level = "debug"\n');
    final conflictPlan = await serviceA.prepare(SyncAction.upload);
    final configEntry = conflictPlan.entries
        .firstWhere((e) => e.analysis.dataset == SyncDataset.config);
    expect(configEntry.needsConfirm, isTrue);
    expect(configEntry.analysis.direction, SyncDirection.conflict);

    await serviceA.apply(conflictPlan, resolutions: {
      SyncDataset.config: SyncDirection.download,
    });
    expect(
      await File('${dirA.path}${Platform.pathSeparator}config.toml').readAsString(),
      'log_level = "warn"\n',
    );
    final after = await serviceA.analyze();
    expect(
      after.firstWhere((e) => e.dataset == SyncDataset.config).direction,
      SyncDirection.upToDate,
    );
  });
}
