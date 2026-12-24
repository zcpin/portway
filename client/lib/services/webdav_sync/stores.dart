import 'dart:convert';
import 'dart:io';

import 'models.dart';

/// WebDAV 连接设置（含密码）与同步基线持久化。
class WebDavSettingsStore {
  WebDavSettingsStore(this.path);
  final String path;

  Future<WebDavSettings> load() async {
    final file = File(path);
    if (!await file.exists()) return const WebDavSettings();
    try {
      return WebDavSettings.fromJson(
        jsonDecode(await file.readAsString()) as Map<String, dynamic>,
      ).normalize();
    } catch (_) {
      return const WebDavSettings();
    }
  }

  Future<void> save(WebDavSettings settings) async {
    final normalized = settings.normalize();
    final file = File(path);
    await file.parent.create(recursive: true);
    final temp = File('$path.tmp');
    await temp.writeAsString(jsonEncode(normalized.toJson()), flush: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', temp.path]);
      } catch (_) {
        // 权限收紧失败不阻断保存；文件仍在用户主目录内。
      }
    }
    await temp.rename(path);
  }
}

class SyncStateStore {
  SyncStateStore(this.path);
  final String path;

  Future<SyncBaselineState> load() async {
    final file = File(path);
    if (!await file.exists()) return const SyncBaselineState();
    try {
      return SyncBaselineState.fromJson(
        jsonDecode(await file.readAsString()) as Map<String, dynamic>,
      );
    } catch (_) {
      return const SyncBaselineState();
    }
  }

  Future<void> save(SyncBaselineState state) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    final temp = File('$path.tmp');
    await temp.writeAsString(jsonEncode(state.toJson()), flush: true);
    await temp.rename(path);
  }
}
