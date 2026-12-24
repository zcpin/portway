import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import '../services/update_controller.dart';
import '../services/update_settings.dart';
import '../services/updates.dart';

class UpdatePanel extends ConsumerStatefulWidget {
  const UpdatePanel({super.key, this.onQuit});
  final Future<void> Function()? onQuit;

  @override
  ConsumerState<UpdatePanel> createState() => _UpdatePanelState();
}

class _UpdatePanelState extends ConsumerState<UpdatePanel> {
  late final TextEditingController _repoCtrl;
  late final TextEditingController _mirrorCtrl;
  late final TextEditingController _toolCtrl;
  bool _checkOnStartup = true;
  String _channel = 'stable';
  bool _dirty = false;
  bool _seeding = false;
  bool _channelSeeded = false;
  bool _saving = false;
  String? _formError;

  @override
  void initState() {
    super.initState();
    _repoCtrl = TextEditingController();
    _mirrorCtrl = TextEditingController();
    _toolCtrl = TextEditingController();
    for (final controller in [_repoCtrl, _mirrorCtrl, _toolCtrl]) {
      controller.addListener(_markDirty);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(updateControllerProvider.notifier).loadInfo();
    });
  }

  @override
  void dispose() {
    for (final controller in [_repoCtrl, _mirrorCtrl, _toolCtrl]) {
      controller.removeListener(_markDirty);
      controller.dispose();
    }
    super.dispose();
  }

  void _markDirty() {
    if (_seeding || _dirty) return;
    setState(() => _dirty = true);
  }

  void _seedFrom(UpdateSettings s) {
    if (_dirty) return;
    _seeding = true;
    _checkOnStartup = s.checkOnStartup;
    if (!_channelSeeded) {
      _channel = s.channel;
      _channelSeeded = true;
    }
    _repoCtrl.text = s.repository;
    _mirrorCtrl.text = s.apiBase;
    _toolCtrl.text = s.toolPath;
    _seeding = false;
  }

  Future<void> _saveSettings() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      final current = ref.read(updateSettingsProvider).valueOrNull ??
          const UpdateSettings();
      await ref.read(updateSettingsProvider.notifier).save(current.copyWith(
            checkOnStartup: _checkOnStartup,
            channel: _channel,
            repository: _repoCtrl.text.trim(),
            apiBase: _mirrorCtrl.text.trim(),
            toolPath: _toolCtrl.text.trim(),
            ignoredVersion: '',
          ));
      if (!mounted) return;
      setState(() => _dirty = false);
      ref.read(updateControllerProvider.notifier).loadInfo();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('更新来源设置已保存')),
        );
      }
    } catch (error) {
      if (mounted) setState(() => _formError = error.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _install() async {
    final state = ref.read(updateControllerProvider);
    final download = state.download;
    if (download == null || widget.onQuit == null) return;
    final installer = download.kind == 'installer';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('升级至 ${download.version}？'),
        content: Text(
          installer
              ? '程序将退出，随后由独立助手静默运行安装包，此安装运行的隧道会暂时中断。\n\n'
                  '用户配置保持原位；若使用系统服务，请先停止服务。'
              : '程序将退出并重启，此安装运行的隧道会暂时中断。\n\n'
                  '用户配置保持原位，便携版旧程序会完整备份；新版本启动失败时自动恢复。'
                  '请先关闭同一安装的其他客户端窗口。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('退出并升级'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref
        .read(updateControllerProvider.notifier)
        .oneClickUpgrade(onQuit: widget.onQuit);
  }

  @override
  Widget build(BuildContext context) {
    final settingsState = ref.watch(updateSettingsProvider);
    final state = ref.watch(updateControllerProvider);
    final info = state.info;
    final check = state.check;
    final download = state.download;
    final disabled = state.busy != null;
    final last = info?.lastResult;

    settingsState.whenData(_seedFrom);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('更新来源', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启动时自动检查更新'),
          subtitle: const Text('发现新版本时在顶部显示升级提示，可一键升级'),
          value: _checkOnStartup,
          onChanged: (value) => setState(() {
            _checkOnStartup = value;
            _dirty = true;
          }),
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const Text('更新渠道'),
            const SizedBox(width: 12),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'stable', label: Text('稳定版')),
                ButtonSegment(value: 'prerelease', label: Text('含预发布版')),
              ],
              selected: {_channel},
              onSelectionChanged: (value) {
                setState(() => _channel = value.single);
                ref.read(updateControllerProvider.notifier).setChannel(value.single);
              },
            ),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _repoCtrl,
          decoration: const InputDecoration(
            labelText: 'GitHub 仓库',
            hintText: 'owner/repository',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _mirrorCtrl,
          decoration: const InputDecoration(
            labelText: 'GitHub API 镜像源（可选）',
            hintText: 'https://mirror.example，留空使用 api.github.com',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _toolCtrl,
          decoration: const InputDecoration(
            labelText: '更新工具路径（可选，高级）',
            hintText: '留空自动查找随包 portway-daemon',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        if (_formError != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SelectableText(
              _formError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          children: [
            FilledButton.icon(
              onPressed: _saving || !_dirty ? null : _saveSettings,
              icon: const Icon(Icons.save_outlined),
              label: Text(_saving ? '保存中…' : '保存来源设置'),
            ),
            if (_dirty)
              TextButton(
                onPressed: () {
                  setState(() => _dirty = false);
                  final current = ref.read(updateSettingsProvider).valueOrNull;
                  if (current != null) _seedFrom(current);
                },
                child: const Text('撤销'),
              ),
          ],
        ),
        const Divider(height: 32),
        if (info != null) ...[
          Text('当前版本 ${info.version} · ${info.platform} ${info.arch}'),
          const SizedBox(height: 4),
          Text('发布来源：${info.repository}'
              '${info.apiBase.isNotEmpty ? '（镜像：${info.apiBase}）' : ''}'),
          if (!info.portable)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(info.reason),
            ),
          if (last != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: SelectableText(switch (last['status']) {
                'updated' =>
                  '上次升级成功：${last['version']}\n原程序备份：${last['backup']}',
                'rolled_back' =>
                  '上次升级未完成，已恢复原程序。${last['error'] ?? ''}',
                'recovery_required' =>
                  '需要恢复原程序备份：${last['backup']}\n${last['error'] ?? ''}',
                _ => '上次升级未修改程序。${last['error'] ?? ''}',
              }),
            ),
          const SizedBox(height: 16),
        ],
        Wrap(
          spacing: 12,
          runSpacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: disabled
                  ? null
                  : () => ref
                      .read(updateControllerProvider.notifier)
                      .check(onQuit: widget.onQuit),
              icon: const Icon(Icons.refresh),
              label: const Text('检查更新'),
            ),
            if (check != null &&
                check.available &&
                (info?.portable == true || check.hasInstaller) &&
                widget.onQuit != null)
              FilledButton.icon(
                onPressed: disabled
                    ? null
                    : () => ref
                        .read(updateControllerProvider.notifier)
                        .oneClickUpgrade(onQuit: widget.onQuit),
                icon: const Icon(Icons.system_update_alt),
                label: Text('一键升级至 ${check.version}'),
              ),
          ],
        ),
        if (state.busy != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Text('${state.busy}…'),
              ],
            ),
          ),
        if (state.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SelectableText(
              state.error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (check != null) ...[
          const SizedBox(height: 16),
          Text(
            check.release == null
                ? '该渠道暂无可用版本。'
                : !check.currentKnown
                    ? '最新版本 ${check.version}；当前构建无法比较版本。'
                    : check.available
                        ? '发现新版本 ${check.version}'
                        : '当前版本已是该渠道的最新版本。',
          ),
          if (check.release != null)
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: check.release!['url'] as String),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('已复制发布页面链接')));
                }
              },
              icon: const Icon(Icons.link),
              label: const Text('复制发布页面链接'),
            ),
          if (check.release != null && !check.hasPortable && !check.hasInstaller)
            const Text('该版本没有适合当前平台且附带校验文件的安装包。'),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              if (check.hasPortable)
                FilledButton.tonalIcon(
                  onPressed: disabled
                      ? null
                      : () => ref
                          .read(updateControllerProvider.notifier)
                          .downloadPackage('portable'),
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('下载并校验便携包'),
                ),
              if (check.hasInstaller)
                FilledButton.tonalIcon(
                  onPressed: disabled
                      ? null
                      : () => ref
                          .read(updateControllerProvider.notifier)
                          .downloadPackage('installer'),
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('下载并校验安装包'),
                ),
            ],
          ),
        ],
        if (download != null) ...[
          const SizedBox(height: 16),
          const Text('下载完成，SHA256 校验通过。'),
          SelectableText(download.path),
          const SizedBox(height: 4),
          SelectableText(
            'SHA256：${download.sha256}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              OutlinedButton.icon(
                onPressed: disabled
                    ? null
                    : () => ref
                        .read(updateServiceProvider)
                        .showDownload(download),
                icon: const Icon(Icons.folder_open),
                label: const Text('打开下载目录'),
              ),
              if (info?.portable == true &&
                  download.kind == 'portable' &&
                  check?.available == true &&
                  widget.onQuit != null)
                FilledButton.icon(
                  onPressed: disabled ? null : _install,
                  icon: const Icon(Icons.system_update_alt),
                  label: const Text('升级便携版'),
                ),
              if (download.kind == 'installer' &&
                  check?.available == true &&
                  widget.onQuit != null)
                FilledButton.icon(
                  onPressed: disabled ? null : _install,
                  icon: const Icon(Icons.install_desktop),
                  label: const Text('运行安装程序升级'),
                ),
            ],
          ),
          if (download.kind == 'installer')
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('一键升级会先退出客户端再静默安装；若使用系统服务，请先停止服务。'),
            )
          else if (info?.portable != true)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('请解压到新的程序目录后运行；已有用户配置可继续使用。系统服务需先停止，再按原安装方式替换。'),
            ),
        ],
      ],
    );
  }
}
