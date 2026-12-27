import '../sources/source_config.dart';
import 'app_database.dart';
import 'diagnostics_log.dart';
import 'net.dart';

/// Moves pre-PR4 cache/user-state keys to the stable source and channel
/// identities before a [Source] can publish rows under those identities.
Future<void> migrateSourceIdentity(AppDatabase db, SourceConfig config) async {
  await db.migrateSourceNamespace(config.legacyCacheId, config.id);
  if (config.kind == SourceKind.m3u) {
    await db.migrateM3uChannelIds(config.id);
  }
}

/// Runs before the first frame, so one source's failure is logged and skipped:
/// thrown, it would leave the app unable to start on every launch. The rows stay
/// under their old key and are retried next time.
Future<void> migrateAllSourceIdentities(
  AppDatabase db,
  Iterable<SourceConfig> configs,
) async {
  for (final config in configs) {
    try {
      await migrateSourceIdentity(db, config);
    } catch (e) {
      DiagnosticsLog.instance.add(
        'library',
        'identity migration failed kind=${config.kind.name} '
            'type=${e.runtimeType} detail=${redactText('$e')}',
      );
    }
  }
}
