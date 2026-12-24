import 'dart:io';
import 'dart:math';

import '../daemon_discovery.dart';

enum SyncDataset {
  config('config', '隧道与 SSH 连接', '当前实例的 config.toml；下载时校验并备份后合并'),
  frp('frp', 'FRP 客户端配置', '当前配置目录下的 frp/clients/*.toml'),
  preferences('preferences', '收藏、排序与打开方式', 'connection_preferences.json'),
  clientSettings('client_settings', '客户端偏好与更新设置', 'client_settings.json、update_settings.json'),
  workspaces('workspaces', '工作区配置', 'workspaces.json 与各工作区配置');

  const SyncDataset(this.key, this.label, this.description);
  final String key;
  final String label;
  final String description;

  static SyncDataset? fromKey(String key) {
    for (final value in SyncDataset.values) {
      if (value.key == key) return value;
    }
    return null;
  }
}

/// WebDAV 连接与同步范围设置。密码仅保存在本机 `~/.portway/webdav_sync.json`。
class WebDavSettings {
  const WebDavSettings({
    this.url = '',
    this.remoteDir = 'portway',
    this.username = '',
    this.password = '',
    this.userAgent = 'Portway/1.0',
    this.datasets = const ['config', 'frp', 'preferences'],
    this.deviceId = '',
  });

  final String url;
  final String remoteDir;
  final String username;
  final String password;
  final String userAgent;
  final List<String> datasets;
  final String deviceId;

  bool get configured => url.isNotEmpty && username.isNotEmpty;

  WebDavSettings copyWith({
    String? url,
    String? remoteDir,
    String? username,
    String? password,
    String? userAgent,
    List<String>? datasets,
    String? deviceId,
  }) => WebDavSettings(
        url: url ?? this.url,
        remoteDir: remoteDir ?? this.remoteDir,
        username: username ?? this.username,
        password: password ?? this.password,
        userAgent: userAgent ?? this.userAgent,
        datasets: datasets ?? this.datasets,
        deviceId: deviceId ?? this.deviceId,
      );

  String get deviceIdOrGenerated {
    if (deviceId.isNotEmpty) return deviceId;
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  WebDavSettings normalize() {
    final rawUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (rawUrl.isNotEmpty) {
      final uri = Uri.tryParse(rawUrl);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery || uri.hasFragment) {
        throw const FormatException('WebDAV 地址需为不带账号与参数的 http(s) URL');
      }
    }
    final dir = remoteDir.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    for (final part in dir.split('/')) {
      if (part == '.' || part == '..' || part.contains('\\')) {
        throw const FormatException('远端目录路径不合法');
      }
    }
    for (final key in datasets) {
      if (SyncDataset.fromKey(key) == null) {
        throw FormatException('未知同步数据项：$key');
      }
    }
    final agent = userAgent.trim();
    if (agent.isEmpty || agent.length > 120) {
      throw const FormatException('User-Agent 需为 1～120 个字符');
    }
    return copyWith(
      url: rawUrl,
      remoteDir: dir,
      username: username.trim(),
      userAgent: agent,
      datasets: datasets.toSet().toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'url': url,
        'remote_dir': remoteDir,
        'username': username,
        'password': password,
        'user_agent': userAgent,
        'datasets': datasets,
        'device_id': deviceIdOrGenerated,
      };

  factory WebDavSettings.fromJson(Map<String, dynamic> json) => WebDavSettings(
        url: json['url'] as String? ?? '',
        remoteDir: json['remote_dir'] as String? ?? 'portway',
        username: json['username'] as String? ?? '',
        password: json['password'] as String? ?? '',
        userAgent: json['user_agent'] as String? ?? 'Portway/1.0',
        datasets: (json['datasets'] as List?)?.cast<String>() ??
            const ['config', 'frp', 'preferences'],
        deviceId: json['device_id'] as String? ?? '',
      );
}

class DatasetManifest {
  const DatasetManifest({
    required this.hash,
    required this.updatedAt,
    required this.deviceId,
    required this.files,
  });

  final String hash;
  final String updatedAt;
  final String deviceId;
  /// 远端相对路径 -> 文件 sha256
  final Map<String, String> files;

  Map<String, dynamic> toJson() => {
        'hash': hash,
        'updated_at': updatedAt,
        'device_id': deviceId,
        'files': files,
      };

  factory DatasetManifest.fromJson(Map<String, dynamic> json) => DatasetManifest(
        hash: json['hash'] as String? ?? '',
        updatedAt: json['updated_at'] as String? ?? '',
        deviceId: json['device_id'] as String? ?? '',
        files: (json['files'] as Map?)?.cast<String, String>() ?? const {},
      );
}

class SyncManifest {
  const SyncManifest({
    this.version = 1,
    required this.deviceId,
    required this.updatedAt,
    required this.datasets,
  });

  final int version;
  final String deviceId;
  final String updatedAt;
  final Map<String, DatasetManifest> datasets;

  Map<String, dynamic> toJson() => {
        'version': version,
        'device_id': deviceId,
        'updated_at': updatedAt,
        'datasets': datasets.map((key, value) => MapEntry(key, value.toJson())),
      };

  factory SyncManifest.fromJson(Map<String, dynamic> json) => SyncManifest(
        version: (json['version'] as num?)?.toInt() ?? 1,
        deviceId: json['device_id'] as String? ?? '',
        updatedAt: json['updated_at'] as String? ?? '',
        datasets: (json['datasets'] as Map?)?.map(
              (key, value) => MapEntry(
                key.toString(),
                DatasetManifest.fromJson((value as Map).cast<String, dynamic>()),
              ),
            ) ??
            const {},
      );
}

/// 单侧同步基线：分别记录上次同步时本地与远端的哈希。
class BaselineEntry {
  const BaselineEntry({required this.localHash, required this.remoteHash});
  final String? localHash;
  final String? remoteHash;

  Map<String, dynamic> toJson() => {
        'local_hash': localHash,
        'remote_hash': remoteHash,
      };

  factory BaselineEntry.fromJson(Map<String, dynamic> json) => BaselineEntry(
        localHash: json['local_hash'] as String?,
        remoteHash: json['remote_hash'] as String?,
      );
}

/// 本机同步基线：记录上次同步时两侧的哈希，用于识别单侧变更与冲突。
class SyncBaselineState {
  const SyncBaselineState({
    this.version = 1,
    this.deviceId = '',
    this.lastSyncAt,
    this.baselines = const {},
  });

  final int version;
  final String deviceId;
  final String? lastSyncAt;
  /// "$dataset|$localScope" -> 上次同步时两侧哈希
  final Map<String, BaselineEntry> baselines;

  Map<String, dynamic> toJson() => {
        'version': version,
        'device_id': deviceId,
        'last_sync_at': lastSyncAt,
        'baselines': baselines.map((k, v) => MapEntry(k, v.toJson())),
      };

  factory SyncBaselineState.fromJson(Map<String, dynamic> json) =>
      SyncBaselineState(
        version: (json['version'] as num?)?.toInt() ?? 1,
        deviceId: json['device_id'] as String? ?? '',
        lastSyncAt: json['last_sync_at'] as String?,
        baselines: (json['baselines'] as Map?)?.map(
              (key, value) => MapEntry(
                key.toString(),
                BaselineEntry.fromJson((value as Map).cast<String, dynamic>()),
              ),
            ) ??
            const {},
      );
}

enum SyncDirection { upToDate, upload, download, conflict }

class DatasetAnalysis {
  const DatasetAnalysis({
    required this.dataset,
    required this.direction,
    required this.localFiles,
    required this.remoteFiles,
    required this.localHash,
    required this.remoteHash,
    required this.baselineHash,
    required this.reason,
  });

  final SyncDataset dataset;
  final SyncDirection direction;
  /// 远端相对路径 -> 本地绝对路径
  final Map<String, String> localFiles;
  /// 远端相对路径 -> 文件 sha256
  final Map<String, String> remoteFiles;
  final String? localHash;
  final String? remoteHash;
  final String? baselineHash;
  final String reason;
}

/// 客户端本地数据目录；与 SettingsStore / WorkspaceStore 保持一致。
class SyncPaths {
  SyncPaths({String? baseDir, String? configPath})
      : baseDir = baseDir ?? _defaultBaseDir(),
        configPath = configPath ?? '$_defaultBaseDir()${Platform.pathSeparator}config.toml';

  static String _defaultBaseDir() {
    final home = DaemonDiscovery.homeDir;
    if (home == null || home.isEmpty) throw StateError('无法确定用户主目录');
    return '$home${Platform.pathSeparator}.portway';
  }

  final String baseDir;
  final String configPath;
  String get configDir => File(configPath).parent.path;
  String get frpDir => '$configDir${Platform.pathSeparator}frp${Platform.pathSeparator}clients';
  String get workspacesDir => '$baseDir${Platform.pathSeparator}workspaces';

  String get settingsFile => '$baseDir${Platform.pathSeparator}webdav_sync.json';
  String get stateFile => '$baseDir${Platform.pathSeparator}webdav_sync_state.json';
  String get connectionPreferences =>
      '$baseDir${Platform.pathSeparator}connection_preferences.json';
  String get clientSettings =>
      '$baseDir${Platform.pathSeparator}client_settings.json';
  String get updateSettings =>
      '$baseDir${Platform.pathSeparator}update_settings.json';
  String get workspacesFile =>
      '$baseDir${Platform.pathSeparator}workspaces.json';

  String scopeFor(SyncDataset dataset) => switch (dataset) {
        SyncDataset.config || SyncDataset.frp => configPath,
        _ => baseDir,
      };
}
