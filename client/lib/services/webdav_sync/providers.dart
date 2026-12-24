import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers.dart';
import 'models.dart';
import 'stores.dart';
import 'sync_service.dart';

final webDavSettingsStoreProvider = Provider<WebDavSettingsStore>((ref) {
  return WebDavSettingsStore(SyncPaths().settingsFile);
});

class WebDavSettingsNotifier extends AsyncNotifier<WebDavSettings> {
  @override
  Future<WebDavSettings> build() =>
      ref.watch(webDavSettingsStoreProvider).load();

  Future<void> save(WebDavSettings settings) async {
    final normalized = settings.normalize();
    await ref.read(webDavSettingsStoreProvider).save(normalized);
    if (ref.mounted) state = AsyncData(normalized);
  }
}

final webDavSettingsProvider =
    AsyncNotifierProvider<WebDavSettingsNotifier, WebDavSettings>(
        WebDavSettingsNotifier.new);

final syncPathsProvider = Provider<SyncPaths>((ref) {
  final info = ref.watch(daemonInfoProvider).valueOrNull;
  return SyncPaths(
    configPath: info != null && info.configPath.isNotEmpty
        ? info.configPath
        : null,
  );
});

final syncServiceProvider = Provider<WebDavSyncService>((ref) {
  final settings =
      ref.watch(webDavSettingsProvider).valueOrNull ?? const WebDavSettings();
  final paths = ref.watch(syncPathsProvider);
  final engine = ref.watch(clientProvider).valueOrNull;
  return WebDavSyncService(
    settings: settings,
    paths: paths,
    engine: engine,
  );
});
