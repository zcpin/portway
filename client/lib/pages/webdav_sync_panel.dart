import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connection_preferences_provider.dart';
import '../providers.dart';
import '../services/settings_store.dart';
import '../services/update_settings.dart';
import '../services/webdav_sync/models.dart';
import '../services/webdav_sync/providers.dart';
import '../services/webdav_sync/sync_service.dart';

class WebDavSyncPanel extends ConsumerStatefulWidget {
  const WebDavSyncPanel({super.key});

  @override
  ConsumerState<WebDavSyncPanel> createState() => _WebDavSyncPanelState();
}

class _WebDavSyncPanelState extends ConsumerState<WebDavSyncPanel> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _dirCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _passCtrl;
  late final TextEditingController _uaCtrl;
  List<String> _selected = const ['config', 'frp', 'preferences'];
  bool _dirty = false;
  bool _seeding = false;
  bool _obscure = true;
  bool _busy = false;
  String? _formError;
  String? _status;
  String? _error;
  List<DatasetAnalysis> _analyses = const [];

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController();
    _dirCtrl = TextEditingController();
    _userCtrl = TextEditingController();
    _passCtrl = TextEditingController();
    _uaCtrl = TextEditingController();
    for (final c in [_urlCtrl, _dirCtrl, _userCtrl, _passCtrl, _uaCtrl]) {
      c.addListener(_markDirty);
    }
  }

  @override
  void dispose() {
    for (final c in [_urlCtrl, _dirCtrl, _userCtrl, _passCtrl, _uaCtrl]) {
      c.removeListener(_markDirty);
      c.dispose();
    }
    super.dispose();
  }

  void _markDirty() {
    if (_seeding || _dirty) return;
    setState(() => _dirty = true);
  }

  void _seedFrom(WebDavSettings s) {
    if (_dirty) return;
    _seeding = true;
    _urlCtrl.text = s.url;
    _dirCtrl.text = s.remoteDir;
    _userCtrl.text = s.username;
    _passCtrl.text = s.password;
    _uaCtrl.text = s.userAgent;
    _selected = s.datasets;
    _seeding = false;
  }

  WebDavSettings _settingsFromForm() {
    final current = ref.read(webDavSettingsProvider).valueOrNull ??
        const WebDavSettings();
    return current.copyWith(
      url: _urlCtrl.text.trim(),
      remoteDir: _dirCtrl.text.trim(),
      username: _userCtrl.text.trim(),
      password: _passCtrl.text,
      userAgent: _uaCtrl.text.trim(),
      datasets: _selected,
    );
  }

  Future<void> _perform(String label, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<WebDavSyncService> _saveAndBuildService() async {
    final settings = _settingsFromForm().normalize();
    await ref.read(webDavSettingsProvider.notifier).save(settings);
    if (mounted) setState(() => _dirty = false);
    return ref.read(syncServiceProvider);
  }

  Future<void> _save() => _perform('保存设置', () async {
        await _saveAndBuildService();
        if (mounted) setState(() => _status = 'WebDAV 设置已保存');
      });

  Future<void> _testConnection() => _perform('测试连接', () async {
        final service = await _saveAndBuildService();
        await service.testConnection();
        if (mounted) setState(() => _status = '连接成功，远端目录可访问');
      });

  Future<void> _initializeRemote() => _perform('初始化远端目录', () async {
        final service = await _saveAndBuildService();
        await service.initializeRemote();
        if (mounted) setState(() => _status = '远端目录已就绪');
      });

  Future<void> _analyze() => _perform('检查同步状态', () async {
        final service = await _saveAndBuildService();
        await service.loadState();
        final analyses = await service.analyze();
        if (mounted) {
          setState(() {
            _analyses = analyses;
            _status = analyses.isEmpty
                ? '未选择同步数据项'
                : '已检查 ${analyses.length} 项数据';
          });
        }
      });

  Future<void> _startSync(SyncAction action) async {
    if (_selected.isEmpty) {
      setState(() => _formError = '请至少勾选一项要同步的数据');
      return;
    }
    await _perform(action == SyncAction.upload ? '上传到 WebDAV' : '从 WebDAV 下载',
        () async {
      final service = await _saveAndBuildService();
      await service.loadState();
      final plan = await service.prepare(action);
      if (plan.hasConflicts) {
        final resolutions = await _confirmConflicts(plan);
        if (resolutions == null) {
          if (mounted) setState(() => _status = '已取消同步');
          return;
        }
        final outcome = await service.apply(plan, resolutions: resolutions);
        await _refreshAfterSync();
        if (mounted) {
          setState(() {
            _analyses = const [];
            _status = outcome.messages.join('\n');
          });
        }
        return;
      }
      if (plan.entries.isEmpty) {
        if (mounted) setState(() => _status = '所选数据项已是最新，无需同步');
        return;
      }
      final outcome = await service.apply(plan);
      await _refreshAfterSync();
      if (mounted) {
        setState(() {
          _analyses = const [];
          _status = outcome.messages.join('\n');
        });
      }
    });
  }

  Future<void> _refreshAfterSync() async {
    await SettingsStore.instance.reload();
    if (!mounted) return;
    ref.invalidate(webDavSettingsProvider);
    ref.invalidate(updateSettingsProvider);
    ref.invalidate(connectionPreferencesProvider);
    ref.invalidate(workspacesProvider);
    ref.invalidate(tunnelsProvider);
    ref.invalidate(sshConnectionsProvider);
    ref.invalidate(frpClientsProvider);
    ref.invalidate(globalSettingsProvider);
  }

  Future<Map<SyncDataset, SyncDirection>?> _confirmConflicts(
    SyncPlan plan,
  ) async {
    final choices = <SyncDataset, SyncDirection>{
      for (final entry in plan.entries)
        if (entry.needsConfirm) entry.analysis.dataset: SyncDirection.upToDate,
    };
    return showDialog<Map<SyncDataset, SyncDirection>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('同步冲突确认'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '以下数据项在本地和远端存在不一致，不会自动覆盖。请逐项选择保留哪一侧：',
                  ),
                  const SizedBox(height: 12),
                  for (final entry in plan.entries.where((e) => e.needsConfirm))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _ConflictRow(
                        entry: entry,
                        value: choices[entry.analysis.dataset]!,
                        onChanged: (value) => setDialogState(() {
                          choices[entry.analysis.dataset] = value;
                        }),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, choices),
              child: const Text('按所选方向执行'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(webDavSettingsProvider).whenData(_seedFrom);
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('连接配置', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        TextField(
          controller: _urlCtrl,
          decoration: const InputDecoration(
            labelText: 'WebDAV 服务器地址',
            hintText: 'https://dav.example.com/dav/',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _dirCtrl,
          decoration: const InputDecoration(
            labelText: '远端目录',
            hintText: 'portway',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _userCtrl,
                decoration: const InputDecoration(
                  labelText: '用户名',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: _passCtrl,
                obscureText: _obscure,
                decoration: InputDecoration(
                  labelText: '密码 / 应用密码',
                  border: const OutlineInputBorder(),
                  isDense: true,
                  suffixIcon: IconButton(
                    icon: Icon(
                        _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _uaCtrl,
          decoration: const InputDecoration(
            labelText: 'User-Agent（部分 WebDAV 服务会限制默认 UA）',
            hintText: 'Portway/1.0',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: _busy || !_dirty ? null : _save,
              icon: const Icon(Icons.save_outlined),
              label: const Text('保存设置'),
            ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _testConnection,
              icon: const Icon(Icons.wifi_tethering),
              label: const Text('测试连接'),
            ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _initializeRemote,
              icon: const Icon(Icons.create_new_folder_outlined),
              label: const Text('初始化远端目录'),
            ),
          ],
        ),
        if (_formError != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_formError!,
                style: TextStyle(color: theme.colorScheme.error)),
          ),
        const Divider(height: 32),
        Text('选择要同步的数据', style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          '私钥文件内容不会被上传；配置中仅保存本机私钥路径。',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        for (final dataset in SyncDataset.values)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _selected.contains(dataset.key),
            onChanged: (checked) => setState(() {
              _selected = checked == true
                  ? [..._selected, dataset.key]
                  : _selected.where((k) => k != dataset.key).toList();
              _dirty = true;
            }),
            title: Text(dataset.label),
            subtitle: Text(dataset.description,
                style: theme.textTheme.bodySmall),
          ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            OutlinedButton.icon(
              onPressed: _busy ? null : _analyze,
              icon: const Icon(Icons.compare_arrows),
              label: const Text('检查同步状态'),
            ),
            FilledButton.tonalIcon(
              onPressed: _busy ? null : () => _startSync(SyncAction.upload),
              icon: const Icon(Icons.cloud_upload_outlined),
              label: const Text('上传到 WebDAV'),
            ),
            FilledButton.tonalIcon(
              onPressed: _busy ? null : () => _startSync(SyncAction.download),
              icon: const Icon(Icons.cloud_download_outlined),
              label: const Text('从 WebDAV 下载'),
            ),
          ],
        ),
        if (_busy)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Text('正在同步…'),
              ],
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SelectableText(_error!,
                style: TextStyle(color: theme.colorScheme.error)),
          ),
        if (_analyses.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text('同步状态', style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          for (final item in _analyses)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Icon(_iconFor(item.direction), size: 16),
                  const SizedBox(width: 8),
                  Expanded(child: Text(item.dataset.label)),
                  Text('${item.reason} · 本地 ${item.localFiles.length} / 远端 ${item.remoteFiles.length}',
                      style: theme.textTheme.bodySmall),
                ],
              ),
            ),
        ],
        if (_status != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SelectableText(_status!),
          ),
      ],
    );
  }

  IconData _iconFor(SyncDirection direction) => switch (direction) {
        SyncDirection.upToDate => Icons.check_circle_outline,
        SyncDirection.upload => Icons.cloud_upload_outlined,
        SyncDirection.download => Icons.cloud_download_outlined,
        SyncDirection.conflict => Icons.warning_amber_outlined,
      };
}

class _ConflictRow extends StatelessWidget {
  const _ConflictRow({
    required this.entry,
    required this.value,
    required this.onChanged,
  });

  final SyncEntry entry;
  final SyncDirection value;
  final ValueChanged<SyncDirection> onChanged;

  @override
  Widget build(BuildContext context) {
    final analysis = entry.analysis;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(analysis.dataset.label,
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              '${analysis.reason}；本地 ${analysis.localFiles.length} 个文件，'
              '远端 ${analysis.remoteFiles.length} 个文件。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                for (final (direction, label) in [
                  (SyncDirection.upToDate, '跳过'),
                  (SyncDirection.upload, '保留本地（上传）'),
                  (SyncDirection.download, '使用远端（下载）'),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: value == direction,
                    onSelected: (_) => onChanged(direction),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
