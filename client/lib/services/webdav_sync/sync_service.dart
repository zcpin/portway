import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../tunnel_engine.dart';
import 'models.dart';
import 'stores.dart';
import 'webdav_client.dart';

enum SyncAction { upload, download }

class SyncEntry {
  const SyncEntry({
    required this.analysis,
    required this.planned,
    required this.needsConfirm,
    required this.reason,
  });

  final DatasetAnalysis analysis;
  final SyncDirection planned;
  final bool needsConfirm;
  final String reason;
}

class SyncPlan {
  const SyncPlan(this.entries);
  final List<SyncEntry> entries;
  bool get hasConflicts => entries.any((e) => e.needsConfirm);
}

class SyncOutcome {
  const SyncOutcome(this.messages);
  final List<String> messages;
}

/// 基于 WebDAV 的手动数据同步：按用户勾选的数据集生成计划，
/// 上传/下载前通过双侧基线检测冲突，由界面显式确认后再执行。
class WebDavSyncService {
  WebDavSyncService({
    required this.settings,
    required this.paths,
    this.engine,
    SyncBaselineState? state,
  })  : _state = state ?? const SyncBaselineState(),
        _client = WebDavClient(
          baseUrl: settings.url,
          remoteDir: settings.remoteDir,
          username: settings.username,
          password: settings.password,
          userAgent: settings.userAgent,
        );

  final WebDavSettings settings;
  final SyncPaths paths;
  final TunnelEngine? engine;
  final WebDavClient _client;
  SyncBaselineState _state;
  SyncBaselineState get state => _state;

  Future<void> loadState() async {
    _state = await SyncStateStore(paths.stateFile).load();
  }

  Future<void> testConnection() => _client.checkConnection();
  Future<void> initializeRemote() => _client.ensureDirectories();

  Future<SyncManifest> readManifest() async {
    final data = await _client.getFile('manifest.json');
    if (data == null || data.isEmpty) {
      return SyncManifest(
        deviceId: settings.deviceIdOrGenerated,
        updatedAt: '',
        datasets: const {},
      );
    }
    try {
      final manifest = SyncManifest.fromJson(
        jsonDecode(utf8.decode(data)) as Map<String, dynamic>,
      );
      if (manifest.version != 1) {
        throw const FormatException('不支持的远端同步清单版本');
      }
      return manifest;
    } catch (error) {
      throw FormatException('远端同步清单无效：$error');
    }
  }

  Future<List<DatasetAnalysis>> analyze([List<SyncDataset>? datasets]) async {
    final manifest = await readManifest();
    final selected = datasets ??
        settings.datasets
            .map(SyncDataset.fromKey)
            .whereType<SyncDataset>()
            .toList();
    final result = <DatasetAnalysis>[];
    for (final dataset in selected) {
      result.add(await _analyze(dataset, manifest));
    }
    return result;
  }

  Future<SyncPlan> prepare(SyncAction action, [List<SyncDataset>? datasets]) async {
    final analyses = await analyze(datasets);
    final entries = <SyncEntry>[];
    for (final analysis in analyses) {
      final expected = action == SyncAction.upload
          ? SyncDirection.upload
          : SyncDirection.download;
      if (analysis.direction == SyncDirection.upToDate) {
        // 两侧哈希相同不必传输；若远端与本地均无文件也直接跳过。
        continue;
      }
      if (action == SyncAction.download && analysis.remoteHash == null) {
        continue;
      }
      if (action == SyncAction.upload && analysis.localHash == null) {
        continue;
      }
      final needsConfirm = analysis.direction != expected;
      entries.add(SyncEntry(
        analysis: analysis,
        planned: expected,
        needsConfirm: needsConfirm,
        reason: needsConfirm
            ? _describeConfirmation(analysis, action)
            : analysis.reason,
      ));
    }
    return SyncPlan(entries);
  }

  String _describeConfirmation(DatasetAnalysis analysis, SyncAction action) {
    switch (analysis.direction) {
      case SyncDirection.conflict:
        return '本地与远端均有修改，需要确认保留哪一侧';
      case SyncDirection.upload:
        return action == SyncAction.download
            ? '本地有未同步的修改，下载将覆盖本地'
            : '远端有未同步的修改，上传将覆盖远端';
      case SyncDirection.download:
        return action == SyncAction.upload
            ? '远端有未同步的修改，上传将覆盖远端'
            : '本地有未同步的修改，下载将覆盖本地';
      case SyncDirection.upToDate:
        return '两侧内容一致';
    }
  }

  /// 按计划执行同步；[resolutions] 为冲突项的用户选择（上传 / 下载 / 跳过）。
  Future<SyncOutcome> apply(
    SyncPlan plan, {
    Map<SyncDataset, SyncDirection> resolutions = const {},
  }) async {
    await _client.ensureDirectories();
    var manifest = await readManifest();
    final messages = <String>[];
    for (final entry in plan.entries) {
      final dataset = entry.analysis.dataset;
      final planned = resolutions[dataset] ?? entry.planned;
      if (planned == SyncDirection.upload) {
        manifest = await _upload(dataset, entry.analysis, manifest);
        messages.add('${dataset.label}：已上传 ${entry.analysis.localFiles.length} 个文件');
      } else if (planned == SyncDirection.download) {
        manifest = await _download(dataset, entry.analysis, manifest);
        messages.add('${dataset.label}：已下载 ${entry.analysis.remoteFiles.length} 个文件');
      } else {
        messages.add('${dataset.label}：已跳过');
      }
    }
    await _client.putFile('manifest.json', utf8.encode(jsonEncode(manifest.toJson())));
    await _saveState();
    return SyncOutcome(messages);
  }

  Future<DatasetAnalysis> _analyze(
    SyncDataset dataset,
    SyncManifest manifest,
  ) async {
    final localFiles = await _localFiles(dataset);
    final localHashes = <String, String>{};
    for (final entry in localFiles.entries) {
      localHashes[entry.key] = await _fileHash(entry.value);
    }
    final localHash = aggregateHash(localHashes);
    final remoteFiles = manifest.datasets[dataset.key]?.files ?? const {};
    final remoteHash = aggregateHash(remoteFiles);
    final baseline = _state.baselines[_baselineKey(dataset)];

    SyncDirection direction;
    String reason;
    if (localHash == remoteHash) {
      direction = SyncDirection.upToDate;
      reason = '两侧一致';
    } else if (baseline == null) {
      if (remoteHash == null) {
        direction = SyncDirection.upload;
        reason = '远端暂无该数据，可上传';
      } else if (localHash == null) {
        direction = SyncDirection.download;
        reason = '本地暂无该数据，可下载';
      } else {
        direction = SyncDirection.conflict;
        reason = '首次同步且两侧均有数据，请选择方向';
      }
    } else {
      final localUnchanged = localHash == baseline.localHash;
      final remoteUnchanged = remoteHash == baseline.remoteHash;
      if (localUnchanged && remoteUnchanged) {
        direction = SyncDirection.upToDate;
        reason = '两侧一致';
      } else if (localUnchanged) {
        direction = SyncDirection.download;
        reason = '远端已更新';
      } else if (remoteUnchanged) {
        direction = SyncDirection.upload;
        reason = '本地已更新';
      } else {
        direction = SyncDirection.conflict;
        reason = '本地与远端均已修改';
      }
    }
    return DatasetAnalysis(
      dataset: dataset,
      direction: direction,
      localFiles: localFiles,
      remoteFiles: remoteFiles,
      localHash: localHash,
      remoteHash: remoteHash,
      baselineHash: baseline?.localHash,
      reason: reason,
    );
  }

  Future<SyncManifest> _upload(
    SyncDataset dataset,
    DatasetAnalysis analysis,
    SyncManifest manifest,
  ) async {
    final hashes = <String, String>{};
    for (final entry in analysis.localFiles.entries) {
      final bytes = await File(entry.value).readAsBytes();
      final hash = sha256.convert(bytes).toString();
      if (analysis.remoteFiles[entry.key] != hash) {
        await _client.putFile(entry.key, bytes);
      }
      hashes[entry.key] = hash;
    }
    final baseline = _state.baselines[_baselineKey(dataset)];
    if (baseline != null) {
      for (final remoteKey in analysis.remoteFiles.keys) {
        if (!hashes.containsKey(remoteKey)) {
          await _client.deleteFile(remoteKey);
        }
      }
    }
    final now = DateTime.now().toUtc().toIso8601String();
    final next = Map<String, DatasetManifest>.from(manifest.datasets);
    next[dataset.key] = DatasetManifest(
      hash: aggregateHash(hashes) ?? '',
      updatedAt: now,
      deviceId: settings.deviceIdOrGenerated,
      files: hashes,
    );
    _setBaseline(dataset, aggregateHash(hashes), aggregateHash(hashes));
    return SyncManifest(
      deviceId: settings.deviceIdOrGenerated,
      updatedAt: now,
      datasets: next,
    );
  }

  Future<SyncManifest> _download(
    SyncDataset dataset,
    DatasetAnalysis analysis,
    SyncManifest manifest,
  ) async {
    final remoteHashes = Map<String, String>.from(analysis.remoteFiles);
    for (final entry in analysis.remoteFiles.entries) {
      final bytes = await _client.getFile(entry.key);
      if (bytes == null) continue;
      if (dataset == SyncDataset.config && entry.key == 'config.toml' && engine != null) {
        // 通过引擎校验、备份并合并，避免直接覆盖运行中的配置。
        final content = utf8.decode(bytes);
        final preview = await engine!.previewImport(content, 'merge');
        await engine!.importConfig(content, 'merge', preview.revision);
        final normalized = utf8.encode((await engine!.exportConfig()).content);
        if (sha256.convert(normalized).toString() != entry.value) {
          await _client.putFile(entry.key, normalized);
          remoteHashes[entry.key] = sha256.convert(normalized).toString();
        }
      } else {
        await _writeAtomic(_localPathFor(dataset, entry.key), bytes);
      }
    }
    if (dataset == SyncDataset.frp && engine != null) {
      for (final key in analysis.remoteFiles.keys) {
        final name = _basename(key).replaceFirst(RegExp(r'\.toml$'), '');
        try {
          await engine!.restartFrpClient(name);
        } catch (_) {
          // 未运行或名称不匹配的客户端无需重启，文件已落盘。
        }
      }
    }
    final localFiles = await _localFiles(dataset);
    final localHashes = <String, String>{};
    for (final entry in localFiles.entries) {
      localHashes[entry.key] = await _fileHash(entry.value);
    }
    final now = DateTime.now().toUtc().toIso8601String();
    final next = Map<String, DatasetManifest>.from(manifest.datasets);
    next[dataset.key] = DatasetManifest(
      hash: aggregateHash(remoteHashes) ?? '',
      updatedAt: now,
      deviceId: manifest.datasets[dataset.key]?.deviceId ?? settings.deviceIdOrGenerated,
      files: remoteHashes,
    );
    _setBaseline(dataset, aggregateHash(localHashes), aggregateHash(remoteHashes));
    return SyncManifest(
      deviceId: manifest.deviceId.isNotEmpty
          ? manifest.deviceId
          : settings.deviceIdOrGenerated,
      updatedAt: now,
      datasets: next,
    );
  }

  String _baselineKey(SyncDataset dataset) =>
      '${dataset.key}|${paths.scopeFor(dataset)}';

  void _setBaseline(SyncDataset dataset, String? localHash, String? remoteHash) {
    final baselines = Map<String, BaselineEntry>.from(_state.baselines);
    baselines[_baselineKey(dataset)] = BaselineEntry(
      localHash: localHash,
      remoteHash: remoteHash,
    );
    _state = SyncBaselineState(
      deviceId: settings.deviceIdOrGenerated,
      lastSyncAt: DateTime.now().toUtc().toIso8601String(),
      baselines: baselines,
    );
  }

  Future<void> _saveState() =>
      SyncStateStore(paths.stateFile).save(_state);

  /// 远端相对路径 -> 本地绝对路径。只包含实际存在的文件。
  Future<Map<String, String>> _localFiles(SyncDataset dataset) async {
    final result = <String, String>{};
    void add(String rel, String abs) {
      if (FileSystemEntity.isFileSync(abs)) result[rel] = abs;
    }

    switch (dataset) {
      case SyncDataset.config:
        add('config.toml', paths.configPath);
      case SyncDataset.frp:
        final dir = Directory(paths.frpDir);
        if (dir.existsSync()) {
          for (final entity in dir.listSync(followLinks: false)) {
            if (entity is File && entity.path.endsWith('.toml')) {
              add('frp/clients/${_basename(entity.path)}', entity.path);
            }
          }
        }
      case SyncDataset.preferences:
        add('connection_preferences.json', paths.connectionPreferences);
      case SyncDataset.clientSettings:
        add('client_settings.json', paths.clientSettings);
        add('update_settings.json', paths.updateSettings);
      case SyncDataset.workspaces:
        add('workspaces.json', paths.workspacesFile);
        final dir = Directory(paths.workspacesDir);
        if (dir.existsSync()) {
          for (final entity in dir.listSync(followLinks: false)) {
            if (entity is! Directory) continue;
            final id = _basename(entity.path);
            if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) continue;
            add('workspaces/$id/config.toml', '${entity.path}${Platform.pathSeparator}config.toml');
            final frpDir = Directory('${entity.path}${Platform.pathSeparator}frp${Platform.pathSeparator}clients');
            if (frpDir.existsSync()) {
              for (final file in frpDir.listSync(followLinks: false)) {
                if (file is File && file.path.endsWith('.toml')) {
                  add('workspaces/$id/frp/clients/${_basename(file.path)}', file.path);
                }
              }
            }
          }
        }
    }
    result.removeWhere((key, value) => key.startsWith('..') || key.contains('\\'));
    return result;
  }

  String _localPathFor(SyncDataset dataset, String rel) {
    if (rel.startsWith('workspaces/') || rel == 'workspaces.json') {
      return '${paths.baseDir}${Platform.pathSeparator}${rel.replaceAll('/', Platform.pathSeparator)}';
    }
    if (rel.startsWith('frp/')) {
      return '${paths.configDir}${Platform.pathSeparator}${rel.replaceAll('/', Platform.pathSeparator)}';
    }
    return '${paths.baseDir}${Platform.pathSeparator}${rel.replaceAll('/', Platform.pathSeparator)}';
  }

  static String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final index = normalized.lastIndexOf('/');
    return index < 0 ? normalized : normalized.substring(index + 1);
  }

  Future<String> _fileHash(String path) async =>
      sha256.convert(await File(path).readAsBytes()).toString();

  static String? aggregateHash(Map<String, String> hashes) {
    if (hashes.isEmpty) return null;
    final sorted = hashes.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final builder = BytesBuilder();
    for (final entry in sorted) {
      builder.add(utf8.encode('${entry.key}\u0000${entry.value}\u0000'));
    }
    return sha256.convert(builder.takeBytes()).toString();
  }

  static Future<void> _writeAtomic(String path, List<int> bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    final temp = File('$path.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(path);
  }
}
