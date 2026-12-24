import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'daemon_discovery.dart';

/// 应用更新来源与自动检查偏好（客户端本地，不写入 daemon 配置）。
class UpdateSettings {
  const UpdateSettings({
    this.checkOnStartup = true,
    this.channel = 'stable',
    this.repository = 'zcpin/portway',
    this.apiBase = '',
    this.toolPath = '',
    this.ignoredVersion = '',
  });

  final bool checkOnStartup;
  final String channel;
  final String repository;
  /// GitHub API 镜像源地址，例如 https://ghproxy.example；留空使用 api.github.com。
  final String apiBase;
  /// 高级：指定更新工具（portway-daemon）路径；留空自动查找随包可执行文件。
  final String toolPath;
  final String ignoredVersion;

  bool get isPrerelease => channel == 'prerelease';

  UpdateSettings copyWith({
    bool? checkOnStartup,
    String? channel,
    String? repository,
    String? apiBase,
    String? toolPath,
    String? ignoredVersion,
  }) => UpdateSettings(
        checkOnStartup: checkOnStartup ?? this.checkOnStartup,
        channel: channel ?? this.channel,
        repository: repository ?? this.repository,
        apiBase: apiBase ?? this.apiBase,
        toolPath: toolPath ?? this.toolPath,
        ignoredVersion: ignoredVersion ?? this.ignoredVersion,
      );

  /// 校验并归一化用户输入；非法配置抛出 [FormatException]。
  UpdateSettings normalize() {
    final repo = repository.trim();
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}$').hasMatch(repo) ||
        repo.endsWith('/.') || repo.endsWith('/..')) {
      throw const FormatException('GitHub 仓库需为 owner/repository 格式');
    }
    final base = apiBase.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isNotEmpty) {
      final uri = Uri.tryParse(base);
      final loopback = uri != null && const {'localhost', '127.0.0.1', '::1'}
          .contains(uri.host.toLowerCase());
      if (uri == null || uri.userInfo.isNotEmpty ||
          uri.query.isNotEmpty || uri.fragment.isNotEmpty ||
          (uri.path.isNotEmpty && uri.path != '/') ||
          !(uri.scheme == 'https' || (uri.scheme == 'http' && loopback)) ||
          uri.host.isEmpty) {
        throw const FormatException('镜像源需为 HTTPS 地址（本机代理可用 http://127.0.0.1），且不含路径与参数');
      }
    }
    final tool = toolPath.trim();
    if (tool.isNotEmpty && !File(tool).existsSync()) {
      throw const FormatException('指定的更新工具文件不存在');
    }
    return copyWith(
      channel: isPrerelease ? 'prerelease' : 'stable',
      repository: repo,
      apiBase: base,
      toolPath: tool,
      ignoredVersion: ignoredVersion.trim(),
    );
  }

  Map<String, dynamic> toJson() => {
        'check_on_startup': checkOnStartup,
        'channel': channel,
        'repository': repository,
        'api_base': apiBase,
        'tool_path': toolPath,
        'ignored_version': ignoredVersion,
      };

  factory UpdateSettings.fromJson(Map<String, dynamic> json) => UpdateSettings(
        checkOnStartup: json['check_on_startup'] as bool? ?? true,
        channel: json['channel'] as String? ?? 'stable',
        repository: json['repository'] as String? ?? 'zcpin/portway',
        apiBase: json['api_base'] as String? ?? '',
        toolPath: json['tool_path'] as String? ?? '',
        ignoredVersion: json['ignored_version'] as String? ?? '',
      );
}

/// 更新设置存储：`<用户主目录>/.portway/update_settings.json`。
class UpdateSettingsStore {
  UpdateSettingsStore({String? directory})
      : _directory = directory ?? _defaultDirectory();

  static final UpdateSettingsStore instance = UpdateSettingsStore();

  final String _directory;
  String get _filePath => '$_directory${Platform.pathSeparator}update_settings.json';

  static String _defaultDirectory() {
    final home = DaemonDiscovery.homeDir;
    if (home == null || home.isEmpty) throw StateError('无法确定用户主目录');
    return '$home${Platform.pathSeparator}.portway';
  }

  Future<UpdateSettings> load() async {
    final file = File(_filePath);
    if (!await file.exists()) return const UpdateSettings();
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) {
        return UpdateSettings.fromJson(decoded).normalize();
      }
    } catch (_) {
      // 配置文件损坏时退回默认值，不阻断启动。
    }
    return const UpdateSettings();
  }

  Future<void> save(UpdateSettings settings) async {
    final normalized = settings.normalize();
    final file = File(_filePath);
    await file.parent.create(recursive: true);
    final temp = File('$_filePath.tmp');
    await temp.writeAsString(jsonEncode(normalized.toJson()), flush: true);
    await temp.rename(_filePath);
  }
}

class UpdateSettingsNotifier extends AsyncNotifier<UpdateSettings> {
  @override
  Future<UpdateSettings> build() => ref.watch(updateSettingsStoreProvider).load();

  Future<void> save(UpdateSettings settings) async {
    await ref.read(updateSettingsStoreProvider).save(settings);
    if (ref.mounted) state = AsyncData(settings.normalize());
  }

  Future<void> ignoreVersion(String version) async {
    final current = state.valueOrNull ?? const UpdateSettings();
    await save(current.copyWith(ignoredVersion: version));
  }
}

final updateSettingsStoreProvider = Provider<UpdateSettingsStore>(
  (ref) => UpdateSettingsStore.instance,
);

final updateSettingsProvider =
    AsyncNotifierProvider<UpdateSettingsNotifier, UpdateSettings>(
        UpdateSettingsNotifier.new);
