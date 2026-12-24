import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'daemon_discovery.dart';
import 'updates.dart';
import 'update_settings.dart';

class UpdateState {
  const UpdateState({
    this.info,
    this.check,
    this.download,
    this.error,
    this.busy,
    this.dismissed = false,
    this.ignoredVersion = '',
    this.channel = 'stable',
    this.lastAutoCheckAt,
  });

  final UpdateInfo? info;
  final UpdateCheck? check;
  final UpdateDownload? download;
  final String? error;
  final String? busy;
  final bool dismissed;
  final String ignoredVersion;
  final String channel;
  final DateTime? lastAutoCheckAt;

  /// 是否存在可提示、可一键升级的新版本（且用户未忽略该版本）。
  bool get hasUpgradeBanner {
    final check = this.check;
    final info = this.info;
    if (check == null || info == null || !check.available || dismissed) {
      return false;
    }
    final version = check.version;
    if (version.isEmpty || version == ignoredVersion) return false;
    return info.portable || check.hasInstaller;
  }

  UpdateState copyWith({
    UpdateInfo? info,
    Object? check = _sentinel,
    Object? download = _sentinel,
    Object? error = _sentinel,
    Object? busy = _sentinel,
    bool? dismissed,
    String? ignoredVersion,
    String? channel,
    DateTime? lastAutoCheckAt,
  }) => UpdateState(
        info: info ?? this.info,
        check: identical(check, _sentinel)
            ? this.check
            : check as UpdateCheck?,
        download: identical(download, _sentinel)
            ? this.download
            : download as UpdateDownload?,
        error: identical(error, _sentinel) ? this.error : error as String?,
        busy: identical(busy, _sentinel) ? this.busy : busy as String?,
        dismissed: dismissed ?? this.dismissed,
        ignoredVersion: ignoredVersion ?? this.ignoredVersion,
        channel: channel ?? this.channel,
        lastAutoCheckAt: lastAutoCheckAt ?? this.lastAutoCheckAt,
      );
}

const _sentinel = Object();

/// 更新流程的共享状态：启动自动检查、设置页和顶部横幅共用同一份结果。
class UpdateController extends Notifier<UpdateState> {
  @override
  UpdateState build() => const UpdateState();

  Future<void> Function()? _onQuit;

  Future<void> loadInfo() async {
    try {
      final info = await ref.read(updateServiceProvider).info();
      if (ref.mounted) state = state.copyWith(info: info);
    } catch (error) {
      if (ref.mounted) state = state.copyWith(error: error.toString());
    }
  }

  Future<void> autoCheck({Future<void> Function()? onQuit}) async {
    final settings =
        ref.read(updateSettingsProvider).valueOrNull ?? const UpdateSettings();
    if (!settings.checkOnStartup || state.busy != null) return;
    state = state.copyWith(channel: settings.channel);
    await check(onQuit: onQuit, manual: false);
  }

  /// 切换检查渠道并持久化设置；立即清除上一次检查结果。
  Future<void> setChannel(String channel) async {
    final value = channel == 'prerelease' ? 'prerelease' : 'stable';
    state = state.copyWith(channel: value, check: null, download: null, error: null);
    final settings =
        ref.read(updateSettingsProvider).valueOrNull ?? const UpdateSettings();
    try {
      await ref
          .read(updateSettingsProvider.notifier)
          .save(settings.copyWith(channel: value));
    } catch (error) {
      if (ref.mounted) state = state.copyWith(error: error.toString());
    }
  }

  Future<void> check({
    Future<void> Function()? onQuit,
    bool manual = true,
  }) async {
    if (state.busy != null) return;
    if (onQuit != null) _onQuit = onQuit;
    final service = ref.read(updateServiceProvider);
    final settings =
        ref.read(updateSettingsProvider).valueOrNull ?? const UpdateSettings();
    final channel = state.channel;
    state = state.copyWith(
      busy: '检查更新',
      error: null,
      dismissed: false,
      ignoredVersion: settings.ignoredVersion,
    );
    try {
      final info = await service.info();
      final result = await service.check(channel);
      if (!ref.mounted) return;
      state = state.copyWith(
        info: info,
        check: result,
        download: null,
        busy: null,
        lastAutoCheckAt: DateTime.now(),
      );
    } catch (error) {
      if (ref.mounted) {
        state = state.copyWith(busy: null, error: error.toString());
      }
    }
  }

  Future<void> _run(String label, Future<void> Function() action) async {
    if (state.busy != null) return;
    state = state.copyWith(busy: label, error: null);
    try {
      await action();
    } catch (error) {
      if (ref.mounted) state = state.copyWith(error: error.toString());
    } finally {
      if (ref.mounted) state = state.copyWith(busy: null);
    }
  }

  Future<void> downloadPackage(String kind) => _run('下载并校验', () async {
        final version = state.check?.version;
        if (version == null || version.isEmpty) return;
        state = state.copyWith(download: null);
        final download =
            await ref.read(updateServiceProvider).download(version, kind);
        if (ref.mounted) state = state.copyWith(download: download);
      });

  /// 一键升级：选择当前安装方式对应的包，下载校验后执行替换或拉起安装程序。
  Future<void> oneClickUpgrade({Future<void> Function()? onQuit}) async {
    final quit = onQuit ?? _onQuit;
    if (quit == null) return;
    final info = state.info;
    final check = state.check;
    if (info == null || check == null || !check.available) return;
    final kind = info.portable
        ? 'portable'
        : check.hasInstaller
            ? 'installer'
            : null;
    if (kind == null) return;

    await _run('下载并校验', () async {
      final service = ref.read(updateServiceProvider);
      final existing = state.download;
      // 已经下载并校验过同版本、同类型的包时直接复用，避免重复下载安装包。
      final download = existing != null &&
              existing.version == check.version &&
              existing.kind == kind &&
              existing.repository == info.repository
          ? existing
          : await service.download(check.version, kind);
      if (!ref.mounted) return;
      state = state.copyWith(download: download);
      if (kind == 'portable') {
        state = state.copyWith(busy: '准备升级并退出');
        final preferences = await ref.read(workspacesProvider.future);
        final paths = <String>{
          ...DaemonDiscovery.candidatePaths,
          if (preferences.selectedPath.isNotEmpty) preferences.selectedPath,
          ...preferences.workspaces.map((w) => w.discoveryPath),
        }.toList();
        await service.install(download, paths, quit);
      } else {
        state = state.copyWith(busy: '启动安装程序并退出');
        await service.installInstaller(download, quit);
      }
    });
  }

  /// 渠道或来源变化后清除上一次检查与下载结果，避免展示过期版本。
  void clearResult() {
    state = state.copyWith(check: null, download: null, error: null);
  }

  Future<void> dismiss() async {
    final version = state.check?.version;
    state = state.copyWith(dismissed: true);
    if (version != null && version.isNotEmpty) {
      try {
        await ref.read(updateSettingsProvider.notifier).ignoreVersion(version);
        if (ref.mounted) {
          state = state.copyWith(ignoredVersion: version);
        }
      } catch (_) {
        // 忽略版本写盘失败不影响当前会话。
      }
    }
  }
}

final updateControllerProvider =
    NotifierProvider<UpdateController, UpdateState>(UpdateController.new);
