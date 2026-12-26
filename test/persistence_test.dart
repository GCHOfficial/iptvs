// Tests for the persistence layer: AppDatabase schema/migrations and the
// LibraryRepository cache behaviour. These exercise the real SQLite engine via
// the FFI factory (desktop), without depending on path_provider.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:iptvs/data/app_database.dart';
import 'package:iptvs/data/library_repository.dart';
import 'package:iptvs/data/secret_locator_vault.dart';
import 'package:iptvs/data/source_identity_migration.dart';
import 'package:iptvs/sources/source.dart';
import 'package:iptvs/sources/source_config.dart';
import 'package:iptvs/sources/source_identity.dart';

import 'support/historical_database_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  FlutterSecureStorage.setMockInitialValues({});
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('iptvs_db_test');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  String dbPath() => '${tempDir.path}/iptv.db';

  group('AppDatabase migrations', () {
    test('upgrades a v1 database to the current schema, preserving data', () async {
      // Build the original (v1) schema by hand, seed a source + channel, then
      // reopen through AppDatabase so the full onUpgrade chain runs.
      sqfliteFfiInit();
      final raw = await databaseFactoryFfi.openDatabase(
        dbPath(),
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE sources (id TEXT PRIMARY KEY, name TEXT NOT NULL, '
              'synced_at INTEGER)',
            );
            await db.execute(
              'CREATE TABLE categories (source_id TEXT NOT NULL, id TEXT NOT NULL, '
              'title TEXT NOT NULL, PRIMARY KEY (source_id, id))',
            );
            await db.execute(
              'CREATE TABLE channels (source_id TEXT NOT NULL, id TEXT NOT NULL, '
              'name TEXT NOT NULL, number INTEGER, logo TEXT, category_id TEXT, '
              'extra TEXT, PRIMARY KEY (source_id, id))',
            );
          },
        ),
      );
      await raw.insert('sources', {
        'id': 'src1',
        'name': 'Legacy',
        'synced_at': DateTime.now().millisecondsSinceEpoch,
      });
      await raw.insert('channels', {
        'source_id': 'src1',
        'id': 'ch1',
        'name': 'Channel One',
        'number': 1,
      });
      await raw.close();

      final db = await AppDatabase.openAt(dbPath());

      // Old data survived the migration.
      final channels = await db.readChannels('src1');
      expect(channels, hasLength(1));
      expect(channels.first.name, 'Channel One');
      // The v9->v10 ALTER added archive_days with a 0 default for legacy rows.
      expect(channels.first.archiveDays, 0);
      expect(await db.lastSynced('src1'), isNotNull);

      // Tables added across later versions are now usable.
      expect(
        await db.mediaSyncState('src1', ContentKind.movie),
        isNull, // queryable (no rows yet), proving the table exists
      );
      await db.close();
    });

    test('opening twice is a no-op upgrade', () async {
      final first = await AppDatabase.openAt(dbPath());
      await first.close();
      final second = await AppDatabase.openAt(dbPath());
      expect(await second.readChannels('missing'), isEmpty);
      await second.close();
    });

    test('fresh create has a usable external_metadata table', () async {
      // Regression: onCreate must build external_metadata, not just the
      // v3->7 upgrade branch — a fresh install was landing at the current
      // schema with the table missing, crashing every metadata query.
      final db = await AppDatabase.openAt(dbPath());
      const item = MediaItem(id: 'm1', title: 'Alpha', kind: ContentKind.movie);
      final metadata = ExternalMetadata(
        provider: 'tmdb',
        providerKey: '123',
        title: 'Alpha (enriched)',
        rating: 8.1,
        refreshedAt: DateTime.fromMillisecondsSinceEpoch(1000),
      );

      await db.cacheExternalMetadata('src1', item, metadata);
      final read = await db.readExternalMetadata('src1', item, 'tmdb');
      expect(read, isNotNull);
      expect(read!.title, 'Alpha (enriched)');
      expect(read.rating, 8.1);
      await db.close();
    });

    test('repairs a v7 database missing external_metadata', () async {
      // A DB created fresh at v7 (the buggy version) has every media table
      // except external_metadata. The v7->8 upgrade must add it.
      sqfliteFfiInit();
      final raw = await databaseFactoryFfi.openDatabase(
        dbPath(),
        options: OpenDatabaseOptions(
          version: 7,
          onCreate: (db, _) async {
            // Minimal v7-era shape: just enough that the v7->8 branch is the
            // only thing that can create external_metadata. `channels` has
            // existed since v1, so include it — the v9->v10 ALTER targets it.
            await db.execute(
              'CREATE TABLE sources (id TEXT PRIMARY KEY, name TEXT NOT NULL, '
              'synced_at INTEGER, epg_synced_at INTEGER)',
            );
            await db.execute(
              'CREATE TABLE channels (source_id TEXT NOT NULL, id TEXT NOT NULL, '
              'name TEXT NOT NULL, number INTEGER, logo TEXT, category_id TEXT, '
              'extra TEXT, PRIMARY KEY (source_id, id))',
            );
            // `programmes` has existed since onCreate/oldV<2, so a genuine v7
            // install always has it too — the v11->v12 index-add branch targets it.
            await db.execute(
              'CREATE TABLE programmes (source_id TEXT NOT NULL, '
              'channel_id TEXT NOT NULL, start INTEGER NOT NULL, '
              'stop INTEGER NOT NULL, title TEXT NOT NULL, description TEXT)',
            );
          },
        ),
      );
      // Prove the table is absent before the upgrade.
      final before = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND "
        "name='external_metadata'",
      );
      expect(before, isEmpty);
      await raw.close();

      final db = await AppDatabase.openAt(dbPath());
      const item = MediaItem(id: 'm1', title: 'Alpha', kind: ContentKind.movie);
      final metadata = ExternalMetadata(
        provider: 'mdblist',
        providerKey: 'tt0001',
        rating: 6.4,
        refreshedAt: DateTime.fromMillisecondsSinceEpoch(2000),
      );

      await db.cacheExternalMetadata('src1', item, metadata);
      final read = await db.readExternalMetadata('src1', item, 'mdblist');
      expect(read, isNotNull);
      expect(read!.rating, 6.4);
      await db.close();
    });
  });

  group('AppDatabase media round-trip', () {
    test('writes and reads back a media library with paging state', () async {
      final db = await AppDatabase.openAt(dbPath());
      const kind = ContentKind.movie;
      final items = [
        const MediaItem(id: 'm1', title: 'Alpha', kind: kind, year: '2001'),
        const MediaItem(id: 'm2', title: 'Beta', kind: kind, rating: 7.5),
      ];

      await db.replaceMediaLibrary(
        'src1',
        kind,
        const [MediaCategory(id: 'c1', title: 'Action', kind: kind)],
        items,
        loadedPages: 1,
        totalPages: 3,
      );

      final read = await db.readMediaItems('src1', kind);
      expect(read.map((i) => i.title), ['Alpha', 'Beta']); // display order
      expect(read.firstWhere((i) => i.id == 'm2').rating, 7.5);

      final sync = await db.mediaSyncState('src1', kind);
      expect(sync, isNotNull);
      expect(sync!.loadedPages, 1);
      expect(sync.totalPages, 3);
      await db.close();
    });
  });

  // Cached models keep their playback locator SEALED (`extra['secretLocator']`)
  // and are only revealed at the Source boundary — see CLAUDE.md "Sealed
  // playback locators". These tests pin both halves: reads never decrypt, and
  // every write path that round-trips an already-sealed model preserves the
  // ciphertext instead of dropping the locator on the floor.
  group('AppDatabase sealed locators', () {
    const url = 'http://provider.invalid/live/acct/tok/1.ts';

    test('channels read back sealed and reveal on demand', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'Src', const [], const [
        Channel(id: 'ch1', name: 'One', extra: {'url': url, 'tvgId': 'one'}),
      ]);

      final sealed = (await db.readChannels('src1')).single;
      expect(sealed.extra, isNot(contains('url')));
      expect(sealed.extra['secretLocator'], isA<String>());
      expect(sealed.extra['tvgId'], 'one');

      expect((await db.revealChannel(sealed)).extra['url'], url);

      // Writing the SEALED model straight back must not lose the locator:
      // protectSecretLocators finds no plaintext locator field and has to fall
      // through to preserving the existing ciphertext. This design leans on
      // that branch on every refresh.
      await db.replaceLibrary('src1', 'Src', const [], [sealed]);
      final again = (await db.readChannels('src1')).single;
      expect(again.extra['secretLocator'], sealed.extra['secretLocator']);
      expect((await db.revealChannel(again)).extra['url'], url);
      await db.close();
    });

    test('media items survive every write path while sealed', () async {
      final db = await AppDatabase.openAt(dbPath());
      const kind = ContentKind.movie;
      const category = MediaCategory(id: 'c1', title: 'Action', kind: kind);

      await db.replaceMediaLibrary(
        'src1',
        kind,
        const [category],
        const [
          MediaItem(
            id: 'm1',
            title: 'Alpha',
            kind: kind,
            // `name` is the provider title that
            // resetEnrichedMediaDisplayFields restores from — it lives in the
            // same (sealed) extra blob as the locator.
            extra: {'cmd': url, 'stream_id': '7', 'name': 'Alpha'},
          ),
        ],
        loadedPages: 1,
        totalPages: 1,
      );

      var sealed = (await db.readMediaItems('src1', kind)).single;
      expect(sealed.extra, isNot(contains('cmd')));
      expect(sealed.extra['stream_id'], '7');
      final ciphertext = sealed.extra['secretLocator'] as String;
      expect((await db.revealMediaItem(sealed)).extra['cmd'], url);

      Future<MediaItem> reread() async => (await db.readMediaItems(
        'src1',
        kind,
      )).firstWhere((i) => i.id == 'm1');

      // replaceMediaLibrary with the sealed model.
      await db.replaceMediaLibrary(
        'src1',
        kind,
        const [category],
        [sealed],
        loadedPages: 1,
        totalPages: 1,
      );
      sealed = await reread();
      expect(sealed.extra['secretLocator'], ciphertext);

      // updateMediaDisplayFields (the metadata-merge write path).
      await db.updateMediaDisplayFields('src1', [
        sealed.copyWith(title: 'Alpha (enriched)'),
      ]);
      sealed = await reread();
      expect(sealed.title, 'Alpha (enriched)');
      expect(sealed.extra['secretLocator'], ciphertext);

      // appendMediaItems (pagination).
      await db.appendMediaItems(
        'src1',
        kind,
        const [
          MediaItem(
            id: 'm2',
            title: 'Beta',
            kind: kind,
            extra: {'cmd': 'http://provider.invalid/vod/2.mkv'},
          ),
        ],
        loadedPages: 2,
        totalPages: 2,
      );
      final appended = (await db.readMediaItems(
        'src1',
        kind,
      )).firstWhere((i) => i.id == 'm2');
      expect(appended.extra, isNot(contains('cmd')));
      expect(
        (await db.revealMediaItem(appended)).extra['cmd'],
        'http://provider.invalid/vod/2.mkv',
      );

      // resetEnrichedMediaDisplayFields rewrites titles straight off the
      // sealed row — it must not strip the locator.
      await db.resetEnrichedMediaDisplayFields(sourceId: 'src1');
      sealed = await reread();
      expect(sealed.title, 'Alpha');
      expect(sealed.extra['secretLocator'], ciphertext);
      expect((await db.revealMediaItem(sealed)).extra['cmd'], url);
      await db.close();
    });

    test('a bulk read decrypts nothing; one reveal decrypts once', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary(
        'src1',
        'Src',
        const [],
        List.generate(
          2000,
          (i) => Channel(
            id: 'ch$i',
            name: 'Channel $i',
            number: i,
            extra: {'url': '$url?i=$i'},
          ),
        ),
      );

      // Counting, never wall-clock: a regression that reintroduces read-time
      // decryption shows up here deterministically.
      final before = db.vault.decryptCount;
      final channels = await db.readChannels('src1');
      expect(channels, hasLength(2000));
      expect(db.vault.decryptCount, before);

      await db.revealChannel(channels.first);
      expect(db.vault.decryptCount, before + 1);
      await db.close();
    });

    test('a catalog longer than one insert chunk keeps order and locators', () async {
      // Covers both halves of the ANR fix at once: the locators are sealed in
      // bulk off the calling isolate, and the rows reach SQLite in several
      // bounded `batch.commit`s inside the one transaction. Sized past both
      // `kInlineLocatorSealRows` (256) and the 1000-row insert chunk, with the
      // category list crossing a chunk boundary too, because the categories are
      // read back by rowid (CLAUDE.md "Category order") and a chunk committed
      // out of list order would be invisible on a short list.
      const count = 2300;
      final db = await AppDatabase.openAt(dbPath());
      final categories = [
        for (var i = 0; i < count; i++)
          Category(id: 'c$i', title: 'Cat ${count - i}'),
      ];
      final channels = [
        for (var i = 0; i < count; i++)
          Channel(
            id: 'ch$i',
            name: 'Channel $i',
            number: i,
            categoryId: 'c$i',
            extra: {'url': '$url?i=$i'},
          ),
      ];
      await db.replaceLibrary('src1', 'Src', categories, channels);

      expect(
        (await db.readCategories('src1')).map((c) => c.id),
        categories.map((c) => c.id),
        reason: 'chunked commits must stay in list order',
      );
      final sealed = await db.readChannels('src1');
      expect(sealed, hasLength(count));
      expect(sealed.every((c) => hasSealedLocator(c.extra)), isTrue);
      for (final i in const [0, 1, 999, 1000, 1001, 2299]) {
        final row = sealed.firstWhere((c) => c.id == 'ch$i');
        expect((await db.revealChannel(row)).extra['url'], '$url?i=$i');
      }

      // The sealed models round-trip back through the bulk path unchanged.
      await db.replaceLibrary('src1', 'Src', categories, sealed);
      final again = await db.readChannels('src1');
      expect(
        {for (final c in again) c.id: c.extra['secretLocator']},
        {for (final c in sealed) c.id: c.extra['secretLocator']},
      );
      await db.close();
    });

    test('a media list longer than one insert chunk keeps order', () async {
      const kind = ContentKind.movie;
      const count = 2300;
      final db = await AppDatabase.openAt(dbPath());
      final categories = [
        for (var i = 0; i < count; i++)
          MediaCategory(id: 'c$i', title: 'Cat ${count - i}', kind: kind),
      ];
      final items = [
        for (var i = 0; i < count; i++)
          MediaItem(
            id: 'm$i',
            title: 'Item $i',
            kind: kind,
            extra: {'cmd': '$url?m=$i'},
          ),
      ];
      await db.replaceMediaLibrary(
        'src1',
        kind,
        categories,
        items,
        loadedPages: 1,
        totalPages: 1,
      );

      expect(
        (await db.readMediaCategories('src1', kind)).map((c) => c.id),
        categories.map((c) => c.id),
      );
      final read = await db.readMediaItems('src1', kind);
      expect(read.map((i) => i.id), items.map((i) => i.id));
      expect(read.every((i) => hasSealedLocator(i.extra)), isTrue);
      expect(
        (await db.revealMediaItem(read.firstWhere((i) => i.id == 'm1500')))
            .extra['cmd'],
        '$url?m=1500',
      );
      await db.close();
    });
  });

  group('AppDatabase legacy cache secret migration', () {
    // `_migrateLegacyCacheSecrets` only runs when `vault.generatedNewKey` is
    // true — a pre-sealing-build upgrade, or a backup-restored install whose
    // key didn't survive. Resetting the mock secure-storage store makes the
    // *next* vault treat its key as freshly generated, which is the signal
    // this migration keys off.
    const url = 'http://provider.invalid/live/acct/tok/1.ts';

    /// Seeds plaintext (unsealed) rows directly via raw SQL, bypassing
    /// `protectSecretLocators` entirely — simulating a cache written before
    /// locator sealing existed.
    Future<void> seedLegacyRows(
      String path, {
      required int channelCount,
      required int mediaCount,
    }) async {
      final seed = await AppDatabase.openAt(path);
      await seed.close();
      final raw = await databaseFactoryFfi.openDatabase(path);
      final batch = raw.batch();
      for (var i = 0; i < channelCount; i++) {
        batch.insert('channels', {
          'source_id': 'src1',
          'id': 'ch$i',
          'name': 'Channel $i',
          'extra': jsonEncode({'url': '$url?i=$i', 'tvgId': 'c$i'}),
        });
      }
      for (var i = 0; i < mediaCount; i++) {
        batch.insert('media_items', {
          'source_id': 'src1',
          'kind': 'movie',
          'id': 'm$i',
          'title': 'Item $i',
          'extra': jsonEncode({'cmd': '$url?m=$i'}),
        });
      }
      await batch.commit(noResult: true);
      await raw.close();
    }

    test(
      'a legacy plaintext cache migrates to sealed rows that reveal correctly',
      () async {
        final path = dbPath();
        await seedLegacyRows(path, channelCount: 2, mediaCount: 2);

        // Simulate the key not surviving (or a pre-sealing-build upgrade): the
        // next vault finds no key in secure storage and generates one, which
        // is exactly `generatedNewKey`'s trigger for this migration.
        FlutterSecureStorage.setMockInitialValues({});

        final db = await AppDatabase.openAt(path);
        final channel = (await db.readChannels('src1'))
            .firstWhere((c) => c.id == 'ch0');
        expect(channel.extra, isNot(contains('url')));
        expect(hasSealedLocator(channel.extra), isTrue);
        expect(channel.extra['tvgId'], 'c0');
        expect((await db.revealChannel(channel)).extra['url'], '$url?i=0');

        final media = (await db.readMediaItems(
          'src1',
          ContentKind.movie,
        )).firstWhere((i) => i.id == 'm1');
        expect(media.extra, isNot(contains('cmd')));
        expect(hasSealedLocator(media.extra), isTrue);
        expect((await db.revealMediaItem(media)).extra['cmd'], '$url?m=1');
        await db.close();
      },
    );

    test('a cache already carrying a sealed row is left alone (regenerate instead)', () async {
      // If any row already looks sealed, the migration can't tell which key
      // sealed it, so it invalidates the regenerable cache instead of
      // guessing. Covers the `hasEncrypted` early-return branch.
      final path = dbPath();
      final seed = await AppDatabase.openAt(path);
      await seed.replaceLibrary('src1', 'Src', const [], [
        Channel(id: 'ch0', name: 'Zero', extra: {'url': url}),
      ]);
      await seed.close();

      FlutterSecureStorage.setMockInitialValues({});

      final db = await AppDatabase.openAt(path);
      expect(await db.readChannels('src1'), isEmpty);
      await db.close();
    });

    test('a legacy cache larger than the inline seal threshold still migrates '
        'correctly (exercises the worker-isolate path)', () async {
      // kInlineLocatorSealRows is 256; comfortably exceeding it per table
      // forces `protectSecretLocatorsBulk` through its `compute` worker
      // path instead of the inline loop — the same technique
      // `secret_locator_vault_test.dart` uses, now proven end-to-end
      // through the migration that used to do this per row inside the
      // write transaction (the ANR this PR fixes).
      const count = kInlineLocatorSealRows + 50;
      final path = dbPath();
      await seedLegacyRows(path, channelCount: count, mediaCount: count);

      FlutterSecureStorage.setMockInitialValues({});

      final db = await AppDatabase.openAt(path);
      final channels = await db.readChannels('src1');
      expect(channels, hasLength(count));
      expect(channels.every((c) => hasSealedLocator(c.extra)), isTrue);
      for (final i in const [0, 1, 255, 256, 305]) {
        final row = channels.firstWhere((c) => c.id == 'ch$i');
        expect((await db.revealChannel(row)).extra['url'], '$url?i=$i');
      }

      final media = await db.readMediaItems('src1', ContentKind.movie);
      expect(media, hasLength(count));
      expect(media.every((i) => hasSealedLocator(i.extra)), isTrue);
      final sample = media.firstWhere((i) => i.id == 'm42');
      expect((await db.revealMediaItem(sample)).extra['cmd'], '$url?m=42');
      await db.close();
    });
  });

  group('AppDatabase favorites', () {
    test('adds, reads, and removes favorites per source and kind', () async {
      final db = await AppDatabase.openAt(dbPath());

      expect(await db.readFavoriteIds('src1', ContentKind.live), isEmpty);
      expect(await db.isFavorite('src1', ContentKind.live, 'ch1'), isFalse);

      await db.setFavorite('src1', ContentKind.live, 'ch1', true);
      await db.setFavorite('src1', ContentKind.live, 'ch2', true);
      await db.setFavorite('src1', ContentKind.movie, 'm1', true);

      expect(await db.readFavoriteIds('src1', ContentKind.live), {
        'ch1',
        'ch2',
      });
      // Kinds are independent.
      expect(await db.readFavoriteIds('src1', ContentKind.movie), {'m1'});
      expect(await db.readFavoriteIds('src1', ContentKind.series), isEmpty);
      // Sources are independent.
      expect(await db.readFavoriteIds('src2', ContentKind.live), isEmpty);
      expect(await db.isFavorite('src1', ContentKind.live, 'ch1'), isTrue);

      // Toggling off removes it; re-adding is idempotent (no PK clash).
      await db.setFavorite('src1', ContentKind.live, 'ch1', false);
      await db.setFavorite('src1', ContentKind.live, 'ch2', true);
      expect(await db.readFavoriteIds('src1', ContentKind.live), {'ch2'});
      await db.close();
    });

    test('reads favorited channels across every source', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'One', const [], const [
        Channel(id: 'ch1', name: 'Alpha', number: 1),
        Channel(id: 'ch2', name: 'Beta', number: 2),
      ]);
      await db.replaceLibrary('src2', 'Two', const [], const [
        Channel(id: 'ch1', name: 'Gamma', number: 3),
      ]);

      // Favorited in two different sources, plus a non-live favorite and a
      // plain unfavorited channel that must not appear.
      await db.setFavorite('src1', ContentKind.live, 'ch1', true);
      await db.setFavorite('src2', ContentKind.live, 'ch1', true);
      await db.setFavorite('src1', ContentKind.movie, 'm1', true);

      final all = await db.readFavoriteChannelsAcrossSources();
      expect(all.map((e) => (e.sourceId, e.channel.id, e.channel.name)), [
        ('src1', 'ch1', 'Alpha'),
        ('src2', 'ch1', 'Gamma'),
      ]);

      // The same item id in two sources stays two distinct entries — the whole
      // point of the source chip on the row.
      expect(all.where((e) => e.channel.id == 'ch1').length, 2);
      await db.close();
    });

    test(
      'cross-source read skips favorites whose channel is uncached',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        await db.replaceLibrary('src1', 'One', const [], const [
          Channel(id: 'ch1', name: 'Alpha'),
        ]);
        await db.setFavorite('src1', ContentKind.live, 'ch1', true);
        // Favorited, but its catalog row is gone (favorites outlive a refresh).
        await db.setFavorite('src1', ContentKind.live, 'ghost', true);

        final all = await db.readFavoriteChannelsAcrossSources();
        expect(all.map((e) => e.channel.id), ['ch1']);
        await db.close();
      },
    );

    test('cross-source read keeps locators sealed', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'One', const [], const [
        Channel(
          id: 'ch1',
          name: 'Alpha',
          extra: {'url': 'http://example.test/live/u/p/1.ts'},
        ),
      ]);
      await db.setFavorite('src1', ContentKind.live, 'ch1', true);

      final before = db.vault.decryptCount;
      final all = await db.readFavoriteChannelsAcrossSources();
      // Same contract as readChannels: a bulk read decrypts nothing, and the
      // caller reveals the single channel it is about to play.
      expect(db.vault.decryptCount, before);
      expect(hasSealedLocator(all.single.channel.extra), isTrue);

      final revealed = await db.revealChannel(all.single.channel);
      expect(revealed.extra['url'], 'http://example.test/live/u/p/1.ts');
      await db.close();
    });

    test('upgrading seeds the outbox with existing favorites', () async {
      // The data-loss guard. Favorites now sync automatically and the pull
      // mirrors the profile, clearing cloud-managed sources before applying the
      // cloud set. A device upgrading with favorites it never pushed would have
      // an empty outbox — and every one of those would be deleted by a sync the
      // user never asked for. Seeding says the true thing: they are local
      // changes the cloud has not been told about.
      final path = dbPath();
      await createReleasedDatabaseFixture(path, 12);
      final db = await AppDatabase.openAt(path);

      final pending = await db.readFavoritesOutbox();
      expect(
        pending.map((e) => (e.sourceId, e.kind, e.itemId, e.add)),
        contains(('released-source', ContentKind.live, 'channel-1', true)),
      );
      // The favorite itself is untouched by the seeding.
      expect(
        await db.readFavoriteIds('released-source', ContentKind.live),
        contains('channel-1'),
      );
      await db.close();
    });

    test('a queued removal survives the upgrade branch re-running', () async {
      // There is no onDowngrade: an older build re-stamps the version down and
      // a newer one then re-runs every branch. The seed must not overwrite a
      // pending *removal* with an add — that would resurrect what the user
      // deleted.
      final path = dbPath();
      await createReleasedDatabaseFixture(path, 12);
      final first = await AppDatabase.openAt(path);
      await first.setFavorite(
        'released-source',
        ContentKind.live,
        'channel-1',
        false,
      );
      expect(
        (await first.readFavoritesOutbox())
            .where((e) => e.itemId == 'channel-1')
            .single
            .add,
        isFalse,
      );
      await first.close();

      // Re-stamp the version down, as an older build would, then reopen.
      final raw = await databaseFactoryFfi.openDatabase(path);
      await raw.setVersion(12);
      await raw.close();

      final second = await AppDatabase.openAt(path);
      expect(
        (await second.readFavoritesOutbox())
            .where((e) => e.itemId == 'channel-1')
            .single
            .add,
        isFalse,
        reason: 'a re-run must not turn a pending removal back into an add',
      );
      await second.close();
    });

    test('survives a library refresh (replaceLibrary)', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary(
        'src1',
        'Src',
        const [Category(id: 'c1', title: 'News')],
        const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
      );
      await db.setFavorite('src1', ContentKind.live, 'ch1', true);

      // A refresh wipes and rewrites channels/categories...
      await db.replaceLibrary(
        'src1',
        'Src',
        const [Category(id: 'c1', title: 'News')],
        const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
      );

      // ...but favorites are a separate table and persist.
      expect(await db.readFavoriteIds('src1', ContentKind.live), {'ch1'});
      await db.close();
    });

    test(
      'categories come back in the provider order, not alphabetical',
      () async {
        // The pane shows `Source.categories()` on a fresh load and the cached
        // read on every load after it. While the cached read sorted by title,
        // those two disagreed: the category order — and, since Favorites derive
        // their order from it, the favorites list — reshuffled between a forced
        // refresh and the next app start.
        final db = await AppDatabase.openAt(dbPath());
        // Deliberately anti-alphabetical, so a title sort is distinguishable.
        const provided = [
          Category(id: 'z', title: 'Zulu'),
          Category(id: 'a', title: 'Alpha'),
          Category(id: 'm', title: 'Mike'),
        ];
        await db.replaceLibrary('src1', 'Src', provided, const [
          Channel(id: 'ch1', name: 'One', categoryId: 'z'),
        ]);

        expect((await db.readCategories('src1')).map((c) => c.id), [
          'z',
          'a',
          'm',
        ]);

        // A refresh that reorders the provider's list is reflected, rather than
        // the first write's order sticking around in freed rowids.
        await db.replaceLibrary(
          'src1',
          'Src',
          const [
            Category(id: 'm', title: 'Mike'),
            Category(id: 'z', title: 'Zulu'),
            Category(id: 'a', title: 'Alpha'),
          ],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'z')],
        );
        expect((await db.readCategories('src1')).map((c) => c.id), [
          'm',
          'z',
          'a',
        ]);
        await db.close();
      },
    );

    test('a second source cannot disturb the first ones order', () async {
      // rowids are handed out across the whole table, so two sources interleave
      // in it — the per-source filter is what keeps each one's order its own.
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'One', const [
        Category(id: 'z', title: 'Zulu'),
        Category(id: 'a', title: 'Alpha'),
      ], const []);
      await db.replaceLibrary('src2', 'Two', const [
        Category(id: 'n', title: 'News'),
      ], const []);
      // Rewriting src1 gives it rowids above src2's; its own order still holds.
      await db.replaceLibrary('src1', 'One', const [
        Category(id: 'z', title: 'Zulu'),
        Category(id: 'a', title: 'Alpha'),
      ], const []);

      expect((await db.readCategories('src1')).map((c) => c.id), ['z', 'a']);
      expect((await db.readCategories('src2')).map((c) => c.id), ['n']);
      await db.close();
    });

    test('media categories keep the provider order too', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceMediaLibrary('src1', ContentKind.movie, const [
        MediaCategory(id: 'z', title: 'Zulu', kind: ContentKind.movie),
        MediaCategory(id: 'a', title: 'Alpha', kind: ContentKind.movie),
      ], const []);

      expect(
        (await db.readMediaCategories(
          'src1',
          ContentKind.movie,
        )).map((c) => c.id),
        ['z', 'a'],
      );
      await db.close();
    });

    test('fresh create exposes a usable favorites table', () async {
      // Regression guard mirroring the external_metadata fix: onCreate (not just
      // the v8->9 repair branch) must build favorites.
      final db = await AppDatabase.openAt(dbPath());
      await db.setFavorite('src1', ContentKind.series, 's1', true);
      expect(await db.readFavoriteIds('src1', ContentKind.series), {'s1'});
      await db.close();
    });
  });

  group('AppDatabase.replaceLibrary onlyIfAbsent', () {
    const cats = [Category(id: 'c1', title: 'News')];
    const seeded = [Channel(id: 'old', name: 'Old', categoryId: 'c1')];
    const fresh = [Channel(id: 'new', name: 'New', categoryId: 'c1')];

    test('writes and reports true when nothing is cached', () async {
      final db = await AppDatabase.openAt(dbPath());
      final wrote = await db.replaceLibrary(
        'src1',
        'Src',
        cats,
        fresh,
        onlyIfAbsent: true,
      );
      expect(wrote, isTrue);
      expect((await db.readChannels('src1')).map((c) => c.id), ['new']);
      expect(await db.lastSynced('src1'), isNotNull);
      await db.close();
    });

    test('leaves a populated cache untouched and reports false', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'Src', cats, seeded);
      final before = await db.lastSynced('src1');

      final wrote = await db.replaceLibrary(
        'src1',
        'Src renamed',
        const [Category(id: 'c2', title: 'Sport')],
        fresh,
        onlyIfAbsent: true,
      );

      expect(wrote, isFalse);
      expect((await db.readChannels('src1')).map((c) => c.id), ['old']);
      expect((await db.readCategories('src1')).map((c) => c.id), ['c1']);
      expect(await db.lastSynced('src1'), before);
      await db.close();
    });

    test(
      'a catalog under a different source id does not block the seed',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        await db.replaceLibrary('other', 'Other', cats, seeded);

        expect(
          await db.replaceLibrary(
            'src1',
            'Src',
            cats,
            fresh,
            onlyIfAbsent: true,
          ),
          isTrue,
        );
        expect((await db.readChannels('src1')).map((c) => c.id), ['new']);
        expect((await db.readChannels('other')).map((c) => c.id), ['old']);
        await db.close();
      },
    );

    test('seeds when synced_at is set but no channel rows survive', () async {
      // The boundary that makes the guard the exact complement of
      // `_loadChannels`'s read gate. That gate needs *both* a `synced_at` and
      // at least one row, so a source with only the former reads as "no cache"
      // — and a guard testing just `synced_at` would refuse to seed it,
      // permanently, since the channel cache has no age check to heal it.
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary('src1', 'Src', cats, seeded);
      await db.replaceLibrary('src1', 'Src', cats, const []);
      expect(await db.lastSynced('src1'), isNotNull);
      expect(await db.readChannels('src1'), isEmpty);

      final wrote = await db.replaceLibrary(
        'src1',
        'Src',
        cats,
        fresh,
        onlyIfAbsent: true,
      );

      expect(wrote, isTrue);
      expect((await db.readChannels('src1')).map((c) => c.id), ['new']);
      await db.close();
    });

    test('the media mirror seeds per (kind, category, parent) key', () async {
      final db = await AppDatabase.openAt(dbPath());
      // The stored `category_id` comes from the item itself (`_mediaItemRow`),
      // not from the `categoryId` argument — and `readMediaItems`, which is
      // what `loadMedia`'s cache gate uses, filters on the stored column. So a
      // fixture whose items carry no category would read as "nothing cached"
      // for every key, which is the honest answer rather than a guard bug.
      const movie = MediaItem(
        id: 'm1',
        title: 'One',
        kind: ContentKind.movie,
        categoryId: 'a',
      );
      const other = MediaItem(
        id: 'm2',
        title: 'Two',
        kind: ContentKind.movie,
        categoryId: 'b',
      );
      const alsoInA = MediaItem(
        id: 'm3',
        title: 'Three',
        kind: ContentKind.movie,
        categoryId: 'a',
      );

      expect(
        await db.replaceMediaLibrary(
          'src1',
          ContentKind.movie,
          const [],
          const [movie],
          categoryId: 'a',
          onlyIfAbsent: true,
        ),
        isTrue,
      );
      // A different category is a different cache key, so it still seeds.
      expect(
        await db.replaceMediaLibrary(
          'src1',
          ContentKind.movie,
          const [],
          const [other],
          categoryId: 'b',
          onlyIfAbsent: true,
        ),
        isTrue,
      );
      // The first key is now populated and must not be overwritten.
      expect(
        await db.replaceMediaLibrary(
          'src1',
          ContentKind.movie,
          const [],
          const [alsoInA],
          categoryId: 'a',
          onlyIfAbsent: true,
        ),
        isFalse,
      );

      expect(
        (await db.readMediaItems(
          'src1',
          ContentKind.movie,
          categoryId: 'a',
        )).map((i) => i.id),
        ['m1'],
      );
      await db.close();
    });
  });

  group('AppDatabase channels', () {
    test('persists a channel catch-up window across replaceLibrary', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary(
        'src1',
        'Src',
        const [Category(id: 'c1', title: 'News')],
        const [
          Channel(
            id: 'arch',
            name: 'Archive',
            categoryId: 'c1',
            archiveDays: 5,
          ),
          Channel(id: 'plain', name: 'Plain', categoryId: 'c1'),
        ],
      );

      final channels = await db.readChannels('src1');
      final byId = {for (final c in channels) c.id: c};
      expect(byId['arch']!.archiveDays, 5);
      expect(byId['arch']!.hasArchive, isTrue);
      expect(byId['plain']!.archiveDays, 0);
      expect(byId['plain']!.hasArchive, isFalse);
      await db.close();
    });

    test('invalidateEpg forgets the sync time but keeps the programmes', () async {
      // Adding an EPG guide changes the *set* of guides, and `_ensureEpg` skips
      // the fetch entirely while the cached guide is younger than its max age —
      // so without this the new guide would be invisible for hours and read as
      // a broken feature.
      //
      // The programmes stay: clearing them would blank every channel's EPG for
      // however long the refetch takes, and for the whole retry interval if it
      // fails, where keeping them means the worst case is the guide the user
      // already had.
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceLibrary(
        'src1',
        'Src',
        const [Category(id: 'c1', title: 'News')],
        const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
      );
      await db.replaceEpg('src1', [
        Programme(
          channelId: 'ch1',
          start: DateTime.utc(2024, 1, 1, 10),
          stop: DateTime.utc(2024, 1, 1, 11),
          title: 'A',
        ),
      ]);
      expect(await db.lastEpgSynced('src1'), isNotNull);

      await db.invalidateEpg('src1');

      expect(await db.lastEpgSynced('src1'), isNull);
      final kept = await db.programmesForChannel(
        'src1',
        'ch1',
        from: DateTime.utc(2024, 1, 1, 9),
        to: DateTime.utc(2024, 1, 1, 12),
      );
      expect(kept, hasLength(1));
      expect(kept.single.title, 'A');
      await db.close();
    });

    test(
      'replaceLibrary does not reset epg_synced_at on a repeat channel refresh',
      () async {
        // Regression pin: replaceLibrary used to INSERT OR REPLACE the
        // sources row, wiping epg_synced_at on every channel refresh
        // regardless of whether EPG itself was touched.
        final db = await AppDatabase.openAt(dbPath());
        await db.replaceLibrary(
          'src1',
          'Src',
          const [Category(id: 'c1', title: 'News')],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
        );
        await db.replaceEpg('src1', [
          Programme(
            channelId: 'ch1',
            start: DateTime.utc(2024, 1, 1, 10),
            stop: DateTime.utc(2024, 1, 1, 11),
            title: 'A',
          ),
        ]);
        final t0 = await db.lastEpgSynced('src1');
        expect(t0, isNotNull);

        // A second, unrelated channel-library refresh must not touch EPG
        // freshness.
        await db.replaceLibrary(
          'src1',
          'Src',
          const [Category(id: 'c1', title: 'News')],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
        );
        expect(await db.lastEpgSynced('src1'), t0);
        await db.close();
      },
    );
  });

  group('AppDatabase series titles for episodes', () {
    // The "Continue watching" rail on the series tab is built from episode
    // rows, whose `title` is the *episode* name — so the rail read as a list of
    // unrelated titles with no indication of which series each belonged to.
    // The series is two hops up: episode -> season -> series, the shape every
    // provider builds.
    Future<void> seedSeries(AppDatabase db) async {
      await db.replaceMediaLibrary('src', ContentKind.series, const [], const [
        MediaItem(id: 'sr1', title: 'Caminandes', kind: ContentKind.series),
      ]);
      await db.replaceMediaLibrary('src', ContentKind.season, const [], const [
        MediaItem(
          id: 'sr1:s1',
          title: 'Season 1',
          kind: ContentKind.season,
          parentId: 'sr1',
          seasonNumber: 1,
        ),
      ], parentId: 'sr1');
      await db.replaceMediaLibrary('src', ContentKind.episode, const [], const [
        MediaItem(
          id: 'e1',
          title: 'Gran Dillama',
          kind: ContentKind.episode,
          parentId: 'sr1:s1',
          seasonNumber: 1,
          episodeNumber: 1,
        ),
        MediaItem(
          id: 'e2',
          title: 'Llamigos',
          kind: ContentKind.episode,
          parentId: 'sr1:s1',
          seasonNumber: 1,
          episodeNumber: 2,
        ),
      ], parentId: 'sr1:s1');
    }

    test('resolves the series two hops up from the episode', () async {
      final db = await AppDatabase.openAt(dbPath());
      await seedSeries(db);
      expect(await db.readSeriesTitlesForEpisodes('src', ['e1', 'e2']), {
        'e1': 'Caminandes',
        'e2': 'Caminandes',
      });
      await db.close();
    });

    test('an episode whose ancestors are not cached is simply absent', () async {
      // Both joins are inner, so a half-cached tree yields no row rather than a
      // blank title — the caller falls back to the episode name.
      final db = await AppDatabase.openAt(dbPath());
      await seedSeries(db);
      await db.replaceMediaLibrary('src', ContentKind.episode, const [], const [
        MediaItem(
          id: 'orphan',
          title: 'Nowhere',
          kind: ContentKind.episode,
          parentId: 'season-never-cached',
        ),
      ], parentId: 'season-never-cached');
      final titles = await db.readSeriesTitlesForEpisodes('src', [
        'e1',
        'orphan',
      ]);
      expect(titles['e1'], 'Caminandes');
      expect(titles.containsKey('orphan'), isFalse);
      await db.close();
    });

    test(
      'never reaches across sources, and an empty list is a no-op',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        await seedSeries(db);
        expect(await db.readSeriesTitlesForEpisodes('other', ['e1']), isEmpty);
        expect(await db.readSeriesTitlesForEpisodes('src', const []), isEmpty);
        await db.close();
      },
    );
  });

  group('AppDatabase playback positions', () {
    test(
      'round-trips a resume position and lists recents newest-first',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        await db.savePlaybackPosition(
          'src',
          ContentKind.movie,
          'm1',
          position: const Duration(minutes: 12),
          duration: const Duration(minutes: 90),
        );
        await db.savePlaybackPosition(
          'src',
          ContentKind.episode,
          'e1',
          position: const Duration(minutes: 3),
          duration: const Duration(minutes: 42),
        );

        final read = await db.readPlaybackPosition(
          'src',
          ContentKind.movie,
          'm1',
        );
        expect(read, isNotNull);
        expect(read!.position, const Duration(minutes: 12));
        expect(read.duration, const Duration(minutes: 90));
        expect(read.progress, closeTo(12 / 90, 0.001));

        final recents = await db.readRecentPositions('src');
        expect(recents.map((p) => p.itemId).toList(), ['e1', 'm1']);
        // Other sources see nothing.
        expect(await db.readRecentPositions('other'), isEmpty);
        await db.close();
      },
    );

    test(
      'finishing a title clears its row; early positions are ignored',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        await db.savePlaybackPosition(
          'src',
          ContentKind.movie,
          'm1',
          position: const Duration(minutes: 30),
          duration: const Duration(minutes: 90),
        );
        // Past the finished threshold -> row removed.
        await db.savePlaybackPosition(
          'src',
          ContentKind.movie,
          'm1',
          position: const Duration(minutes: 88),
          duration: const Duration(minutes: 90),
        );
        expect(
          await db.readPlaybackPosition('src', ContentKind.movie, 'm1'),
          isNull,
        );
        // Under 10s in -> not worth a row.
        await db.savePlaybackPosition(
          'src',
          ContentKind.movie,
          'm2',
          position: const Duration(seconds: 5),
          duration: const Duration(minutes: 90),
        );
        expect(
          await db.readPlaybackPosition('src', ContentKind.movie, 'm2'),
          isNull,
        );
        await db.close();
      },
    );

    test(
      'v10 database gains the playback_positions table on upgrade',
      () async {
        // Simulate a pre-v11 install: open at v10 (no positions table), then
        // reopen through AppDatabase so the oldV < 11 repair branch runs.
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        final raw = await openDatabase(
          dbPath(),
          version: 10,
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE sources (id TEXT PRIMARY KEY, '
              'name TEXT NOT NULL, synced_at INTEGER, epg_synced_at INTEGER)',
            );
            // `programmes` has existed since onCreate/oldV<2, so a genuine v10
            // install always has it too — the v11->v12 index-add branch targets it.
            await db.execute(
              'CREATE TABLE programmes (source_id TEXT NOT NULL, '
              'channel_id TEXT NOT NULL, start INTEGER NOT NULL, '
              'stop INTEGER NOT NULL, title TEXT NOT NULL, description TEXT)',
            );
          },
        );
        await raw.close();

        final db = await AppDatabase.openAt(dbPath());
        await db.savePlaybackPosition(
          'src',
          ContentKind.movie,
          'm1',
          position: const Duration(minutes: 12),
          duration: const Duration(minutes: 90),
        );
        expect(
          await db.readPlaybackPosition('src', ContentKind.movie, 'm1'),
          isNotNull,
        );
        await db.close();
      },
    );
  });

  group('AppDatabase programmes', () {
    test(
      'programmesForChannels batches the window query per channel',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        DateTime t(int h) => DateTime.utc(2024, 1, 1, h);
        await db.replaceEpg('src1', [
          Programme(channelId: 'ch1', start: t(10), stop: t(11), title: 'A'),
          Programme(channelId: 'ch1', start: t(11), stop: t(12), title: 'B'),
          Programme(channelId: 'ch2', start: t(10), stop: t(11), title: 'C'),
          Programme(
            channelId: 'ch3',
            start: t(1),
            stop: t(2),
            title: 'OutOfWindow',
          ),
        ]);

        final byChannel = await db.programmesForChannels(
          'src1',
          ['ch1', 'ch2', 'ch3'],
          from: t(10),
          to: t(12),
        );

        expect(byChannel['ch1']!.map((p) => p.title), ['A', 'B']);
        expect(byChannel['ch2']!.map((p) => p.title), ['C']);
        expect(byChannel.containsKey('ch3'), isFalse);
        expect(
          await db.programmesForChannels(
            'src1',
            const [],
            from: t(0),
            to: t(23),
          ),
          isEmpty,
        );
        await db.close();
      },
    );

    test('returns a channel\'s programmes overlapping a window, ordered', () async {
      final db = await AppDatabase.openAt(dbPath());
      DateTime t(int h, [int m = 0]) => DateTime.utc(2024, 1, 1, h, m);
      await db.replaceEpg('src1', [
        Programme(channelId: 'ch1', start: t(8), stop: t(9), title: 'Early'),
        Programme(channelId: 'ch1', start: t(10), stop: t(11), title: 'A'),
        Programme(channelId: 'ch1', start: t(11), stop: t(12), title: 'B'),
        Programme(channelId: 'ch1', start: t(13), stop: t(14), title: 'Late'),
        Programme(channelId: 'ch2', start: t(10), stop: t(11), title: 'Other'),
      ]);

      final progs = await db.programmesForChannel(
        'src1',
        'ch1',
        from: t(10),
        to: t(12),
      );
      // Ordered by start; other channels excluded; out-of-window dropped.
      expect(progs.map((p) => p.title), ['A', 'B']);

      // Overlap, not containment: a window edge that cuts through A and B still
      // includes both (A ends after `from`, B starts before `to`).
      final overlap = await db.programmesForChannel(
        'src1',
        'ch1',
        from: t(10, 30),
        to: t(11, 30),
      );
      expect(overlap.map((p) => p.title), ['A', 'B']);

      // A window before any cached programme is empty.
      final empty = await db.programmesForChannel(
        'src1',
        'ch1',
        from: t(0),
        to: t(1),
      );
      expect(empty, isEmpty);
      await db.close();
    });

    test(
      'a failure mid-insert rolls back the whole replaceEpg transaction',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        DateTime t(int h, [int m = 0]) => DateTime.utc(2024, 1, 1, h, m);
        // Seed the sources row first — replaceEpg's timestamp update is a
        // no-op without it, which would make `before` trivially null.
        await db.replaceLibrary(
          'src1',
          'Src',
          const [Category(id: 'c1', title: 'News')],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
        );
        final good = Programme(
          channelId: 'ch1',
          start: t(10),
          stop: t(11),
          title: 'Good',
        );
        await db.replaceEpg('src1', [good]);
        final before = await db.lastEpgSynced('src1');
        expect(before, isNotNull);

        // The iterable yields one row, then throws mid-loop — proves the
        // delete + partial insert both roll back together with the timestamp.
        await expectLater(
          db.replaceEpg(
            'src1',
            _throwingProgrammes(
              Programme(
                channelId: 'ch1',
                start: t(12),
                stop: t(13),
                title: 'Partial',
              ),
            ),
          ),
          throwsA(isA<StateError>()),
        );

        final result = await db.nowNext('src1', t(10, 30));
        expect(result.now['ch1']?.title, 'Good');
        expect(await db.lastEpgSynced('src1'), before);
        await db.close();
      },
    );
  });

  group('AppDatabase.replaceEpgStream', () {
    test(
      'a success-empty stream clears stale rows and advances epg_synced_at',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        DateTime t(int h, [int m = 0]) => DateTime.utc(2024, 1, 1, h, m);
        await db.replaceLibrary(
          'src1',
          'Src',
          const [Category(id: 'c1', title: 'News')],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
        );
        await db.replaceEpg('src1', [
          Programme(
            channelId: 'ch1',
            start: t(10),
            stop: t(11),
            title: 'Stale',
          ),
        ]);

        // Millisecond-truncated to match epg_synced_at's storage precision —
        // an empty stream is fast enough end-to-end that comparing against a
        // microsecond-precision `DateTime.now()` was flaky (the stored value
        // can floor into the same millisecond as a `beforeCall` that's a
        // fraction of a millisecond ahead of it).
        final beforeCall = DateTime.fromMillisecondsSinceEpoch(
          DateTime.now().millisecondsSinceEpoch,
        );
        await db.replaceEpgStream(
          'src1',
          const Stream<List<Programme>>.empty(),
        );

        final result = await db.nowNext('src1', t(10, 30));
        expect(result.now, isEmpty);
        final synced = await db.lastEpgSynced('src1');
        expect(synced, isNotNull);
        expect(
          synced!.isAtSameMomentAs(beforeCall) || synced.isAfter(beforeCall),
          isTrue,
        );
        await db.close();
      },
    );

    test(
      'a mid-stream error retains the last-good guide and old timestamp',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        DateTime t(int h, [int m = 0]) => DateTime.utc(2024, 1, 1, h, m);
        await db.replaceLibrary(
          'src1',
          'Src',
          const [Category(id: 'c1', title: 'News')],
          const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
        );
        await db.replaceEpg('src1', [
          Programme(channelId: 'ch1', start: t(10), stop: t(11), title: 'Good'),
        ]);
        final before = await db.lastEpgSynced('src1');
        expect(before, isNotNull);

        Stream<List<Programme>> throwingBatches() async* {
          yield [
            Programme(
              channelId: 'ch1',
              start: t(12),
              stop: t(13),
              title: 'Partial',
            ),
          ];
          throw StateError('epg batch feed failed mid-stream');
        }

        await expectLater(
          db.replaceEpgStream('src1', throwingBatches()),
          throwsA(isA<StateError>()),
        );

        final result = await db.nowNext('src1', t(10, 30));
        expect(result.now['ch1']?.title, 'Good');
        expect(await db.lastEpgSynced('src1'), before);
        await db.close();
      },
    );

    test('a completed multi-batch stream lands all rows atomically', () async {
      final db = await AppDatabase.openAt(dbPath());
      DateTime t(int h, [int m = 0]) => DateTime.utc(2024, 1, 1, h, m);
      await db.replaceLibrary(
        'src1',
        'Src',
        const [Category(id: 'c1', title: 'News')],
        const [Channel(id: 'ch1', name: 'One', categoryId: 'c1')],
      );

      Stream<List<Programme>> batches() async* {
        yield [
          Programme(channelId: 'ch1', start: t(10), stop: t(11), title: 'A'),
        ];
        yield [
          Programme(channelId: 'ch1', start: t(11), stop: t(12), title: 'B'),
        ];
        yield [
          Programme(channelId: 'ch1', start: t(12), stop: t(13), title: 'C'),
        ];
      }

      final metrics = await db.replaceEpgStream('src1', batches());

      final progs = await db.programmesForChannel(
        'src1',
        'ch1',
        from: t(9),
        to: t(14),
      );
      expect(progs.map((p) => p.title), ['A', 'B', 'C']);
      expect(await db.lastEpgSynced('src1'), isNotNull);
      expect(metrics.providerDuration, isNot(Duration.zero));
      expect(metrics.databaseDuration, isNot(Duration.zero));
      await db.close();
    });
  });

  group('AppDatabase EPG index', () {
    Future<Set<String>> programmeIndexes(String path) async {
      // A fresh connection to inspect sqlite_master. `openDatabase` here is
      // singleInstance by default, so it must run *after* the AppDatabase
      // connection to the same path has been closed — otherwise it hands
      // back (and then closes) that very same shared connection.
      final raw = await databaseFactoryFfi.openDatabase(path);
      final rows = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' "
        "AND tbl_name='programmes'",
      );
      await raw.close();
      return {for (final r in rows) r['name'] as String};
    }

    test('the EPG indexes exist on a fresh database', () async {
      final path = dbPath();
      final db = await AppDatabase.openAt(path);
      await db.close();
      expect(
        await programmeIndexes(path),
        containsAll([
          'idx_prog_lookup',
          'idx_prog_source_start',
          'idx_prog_now',
        ]),
      );
    });

    test(
      'a v11 database gains the EPG indexes on upgrade, keeping seeded EPG',
      () async {
        final path = dbPath();
        await createReleasedDatabaseFixture(path, 11);

        final db = await AppDatabase.openAt(path);
        // The fixture's seeded programme survived the upgrade to current.
        final progs = await db.programmesForChannel(
          'released-source',
          'channel-1',
          from: DateTime.fromMillisecondsSinceEpoch(0),
          to: DateTime.fromMillisecondsSinceEpoch(3000),
        );
        expect(progs.map((p) => p.title), ['Fixture Programme']);
        await db.close();

        expect(
          await programmeIndexes(path),
          containsAll([
            'idx_prog_lookup',
            'idx_prog_source_start',
            'idx_prog_now',
          ]),
        );
      },
    );

    test('a v12 database gains idx_prog_now on upgrade', () async {
      final path = dbPath();
      await createReleasedDatabaseFixture(path, 12);
      expect(await programmeIndexes(path), isNot(contains('idx_prog_now')));

      final db = await AppDatabase.openAt(path);
      await db.close();

      expect(await programmeIndexes(path), contains('idx_prog_now'));
    });

    // Re-entrancy: an older build opened against a newer file silently
    // re-stamps the version down (no `onDowngrade` handler), so the upgrade
    // branches run again over a schema that already has their changes.
    test(
      're-running the v13 branch over the current schema is a no-op',
      () async {
        final path = dbPath();
        final db = await AppDatabase.openAt(path);
        await db.close();
        final before = await programmeIndexes(path);

        final raw = await databaseFactoryFfi.openDatabase(path);
        await raw.setVersion(12);
        await raw.close();

        final reopened = await AppDatabase.openAt(path);
        await reopened.close();
        expect(await programmeIndexes(path), before);
      },
    );

    group('now/next query plans', () {
      late AppDatabase db;
      final firstStart = DateTime.utc(2026, 1, 1);
      final at = firstStart.add(const Duration(minutes: 30));

      setUp(() async {
        db = await AppDatabase.openAt(dbPath());
        const channelCount = 2000;
        const perChannel = 10; // ~20k programmes total.
        await db.replaceEpg('perf-source', <Programme>[
          for (var c = 0; c < channelCount; c++)
            for (var i = 0; i < perChannel; i++)
              Programme(
                channelId: 'channel-$c',
                start: firstStart.add(Duration(hours: i)),
                stop: firstStart.add(Duration(hours: i + 1)),
                title: 'P$c-$i',
              ),
        ]);
      });

      tearDown(() => db.close());

      test('the "now" half is served by the covering idx_prog_now', () async {
        final plan = await db.explainNowQueryPlan('perf-source', at);
        expect(plan.any((d) => d.contains('idx_prog_now')), isTrue);
      });

      // Without the `INDEXED BY` pin the planner drives this off
      // `idx_prog_source_start` and has to sort every future programme into a
      // temp B-tree — same rows out, an order of magnitude slower. Results
      // alone can't catch that, so the plan is the assertion.
      test(
        'the "next" half streams off idx_prog_lookup with no temp B-tree',
        () async {
          final plan = await db.explainNextQueryPlan('perf-source', at);
          expect(plan.any((d) => d.contains('idx_prog_lookup')), isTrue);
          expect(plan.any((d) => d.contains('TEMP B-TREE')), isFalse);
        },
      );
    });
  });

  group('AppDatabase.nowNextForChannels', () {
    // Additive/windowed counterpart of `nowNext`, not yet wired into the UI.
    final firstStart = DateTime.utc(2026, 1, 1);

    Future<AppDatabase> seeded() async {
      final db = await AppDatabase.openAt(dbPath());
      await db.replaceEpg('src', <Programme>[
        for (final c in ['a', 'b', 'c'])
          for (var i = 0; i < 4; i++)
            Programme(
              channelId: c,
              start: firstStart.add(Duration(hours: i)),
              stop: firstStart.add(Duration(hours: i + 1)),
              title: '$c-$i',
            ),
      ]);
      return db;
    }

    test('matches nowNext restricted to the requested channels', () async {
      final db = await seeded();
      final at = firstStart.add(const Duration(minutes: 30));
      final full = await db.nowNext('src', at);
      final windowed = await db.nowNextForChannels('src', ['a', 'c'], at);

      expect(windowed.now.keys, unorderedEquals(['a', 'c']));
      expect(windowed.next.keys, unorderedEquals(['a', 'c']));
      for (final id in ['a', 'c']) {
        expect(windowed.now[id]!.title, full.now[id]!.title);
        expect(windowed.next[id]!.title, full.next[id]!.title);
        expect(windowed.now[id]!.start, full.now[id]!.start);
        expect(windowed.next[id]!.start, full.next[id]!.start);
      }
      await db.close();
    });

    test('empty ids, unknown ids, and duplicates are harmless', () async {
      final db = await seeded();
      final at = firstStart.add(const Duration(minutes: 30));
      final empty = await db.nowNextForChannels('src', const [], at);
      expect(empty.now, isEmpty);
      expect(empty.next, isEmpty);

      final mixed = await db.nowNextForChannels('src', ['a', 'a', 'zz'], at);
      expect(mixed.now.keys, ['a']);
      expect(mixed.next.keys, ['a']);
      await db.close();
    });

    test('chunks past the bound-variable limit', () async {
      final db = await seeded();
      final at = firstStart.add(const Duration(minutes: 30));
      // Well over the 500-id chunk so the loop runs several times.
      final ids = ['b', for (var i = 0; i < 1200; i++) 'filler-$i'];
      final result = await db.nowNextForChannels('src', ids, at);
      expect(result.now.keys, ['b']);
      expect(result.next.keys, ['b']);
      await db.close();
    });

    test('past the end of the guide there is no next', () async {
      final db = await seeded();
      final at = firstStart.add(const Duration(hours: 3, minutes: 30));
      final result = await db.nowNextForChannels('src', ['a'], at);
      expect(result.now['a']!.title, 'a-3');
      expect(result.next, isEmpty);
      await db.close();
    });
  });

  group('stable identity migration', () {
    test('moves cache, favorites, EPG, and positions atomically', () async {
      final db = await AppDatabase.openAt(dbPath());
      final now = DateTime.now();
      await db.replaceLibrary(
        'xtream:http://provider.invalid|old-user',
        'Provider',
        const [Category(id: 'news', title: 'News')],
        const [Channel(id: '42', name: 'Channel', categoryId: 'news')],
      );
      await db.replaceEpg('xtream:http://provider.invalid|old-user', [
        Programme(
          channelId: '42',
          start: now.subtract(const Duration(minutes: 5)),
          stop: now.add(const Duration(minutes: 25)),
          title: 'Now',
        ),
      ]);
      await db.setFavorite(
        'xtream:http://provider.invalid|old-user',
        ContentKind.live,
        '42',
        true,
      );
      await db.savePlaybackPosition(
        'xtream:http://provider.invalid|old-user',
        ContentKind.movie,
        'movie-7',
        position: const Duration(minutes: 12),
        duration: const Duration(minutes: 90),
      );

      await db.migrateSourceNamespace(
        'xtream:http://provider.invalid|old-user',
        'stable-source-uuid',
      );

      expect(await db.readChannels('stable-source-uuid'), hasLength(1));
      expect(await db.readFavoriteIds('stable-source-uuid', ContentKind.live), {
        '42',
      });
      expect(
        await db.readPlaybackPosition(
          'stable-source-uuid',
          ContentKind.movie,
          'movie-7',
        ),
        isNotNull,
      );
      expect(
        (await db.nowNext('stable-source-uuid', now)).now['42']?.title,
        'Now',
      );
      expect(
        await db.readChannels('xtream:http://provider.invalid|old-user'),
        isEmpty,
      );
      await db.close();
    });

    test(
      'a source cached under both names merges instead of throwing',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        const news = Category(id: 'news', title: 'News');
        final now = DateTime.now();
        Future<void> seed(String id, String name, String movie) async {
          await db.replaceLibrary(
            id,
            name,
            const [news],
            [Channel(id: '1', name: name, categoryId: 'news')],
          );
          await db.replaceEpg(id, [
            Programme(
              channelId: '1',
              start: now.subtract(const Duration(minutes: 5)),
              stop: now.add(const Duration(minutes: 25)),
              title: name,
            ),
          ]);
          await db.savePlaybackPosition(
            id,
            ContentKind.movie,
            movie,
            position: const Duration(minutes: 1),
            duration: const Duration(minutes: 90),
          );
        }

        await seed('demo', 'old', 'only-old');
        await seed('uuid', 'new', 'only-new');
        await db.setFavorite('demo', ContentKind.live, '1', true);
        await db.setFavorite('uuid', ContentKind.live, '1', true);
        await db.setFavorite('demo', ContentKind.live, '2', true);

        for (var launch = 0; launch < 2; launch++) {
          await db.migrateSourceNamespace('demo', 'uuid');
          expect((await db.readChannels('uuid')).map((c) => c.name), ['new']);
          expect((await db.nowNext('uuid', now)).now['1']?.title, 'new');
          expect(await db.readFavoriteIds('uuid', ContentKind.live), {
            '1',
            '2',
          });
          for (final movie in ['only-old', 'only-new']) {
            expect(
              await db.readPlaybackPosition('uuid', ContentKind.movie, movie),
              isNotNull,
            );
          }
          expect(await db.readChannels('demo'), isEmpty);
        }
        await db.close();
      },
    );

    test('a failing migration does not stop startup', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.close();
      await migrateAllSourceIdentities(db, [
        const SourceConfig(
          id: 'uuid',
          kind: SourceKind.demo,
          label: 'Demo',
          fields: {},
        ),
      ]);
    });

    test(
      'rewrites legacy M3U URL keys without losing favorites or EPG',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        const locator =
            'HTTP://Example.Invalid:80/a/../live/1.ts?username=u&password=p';
        final stableId = stableM3uChannelId(locator);
        final now = DateTime.now();
        await db.replaceLibrary(
          'stable-m3u-source',
          'M3U',
          const [Category(id: 'news', title: 'News')],
          const [
            Channel(
              id: locator,
              name: 'Channel',
              categoryId: 'news',
              extra: {'url': locator, 'tvgId': 'channel.one'},
            ),
          ],
        );
        await db.replaceEpg('stable-m3u-source', [
          Programme(
            channelId: locator,
            start: now.subtract(const Duration(minutes: 5)),
            stop: now.add(const Duration(minutes: 25)),
            title: 'Now',
          ),
        ]);
        await db.setFavorite(
          'stable-m3u-source',
          ContentKind.live,
          locator,
          true,
        );

        await db.migrateM3uChannelIds('stable-m3u-source');

        expect(
          (await db.readChannels('stable-m3u-source')).single.id,
          stableId,
        );
        expect(
          await db.readFavoriteIds('stable-m3u-source', ContentKind.live),
          {stableId},
        );
        expect(
          (await db.nowNext('stable-m3u-source', now)).now[stableId]?.title,
          'Now',
        );
        await db.close();
      },
    );

    // `migrateM3uChannelIds` runs for every M3U source on every boot, twice
    // (main.dart before first paint, then HomeShell). The already-migrated
    // case has to cost nothing.
    test('an already-migrated M3U source performs no writes', () async {
      final path = dbPath();
      final db = await AppDatabase.openAt(path);
      const locator = 'http://example.invalid/live/1.ts';
      final stableId = stableM3uChannelId(locator);
      final now = DateTime.now();
      await db.replaceLibrary('m3u-src', 'M3U', const [], const [
        Channel(
          id: locator,
          name: 'Channel',
          extra: {'url': locator, 'tvgId': 'channel.one'},
        ),
      ]);
      await db.replaceEpg('m3u-src', [
        Programme(
          channelId: locator,
          start: now.subtract(const Duration(minutes: 5)),
          stop: now.add(const Duration(minutes: 25)),
          title: 'Now',
        ),
      ]);
      await db.setFavorite('m3u-src', ContentKind.live, locator, true);

      // `singleInstance` is on by default, so opening the same path while the
      // AppDatabase holds it hands back that very connection — which is what
      // makes `total_changes()` (a per-connection counter) observe the
      // migration's writes. Deliberately not closed: `db.close()` owns it.
      final shared = await databaseFactoryFfi.openDatabase(path);
      Future<int> totalChanges() async =>
          (await shared.rawQuery('SELECT total_changes() AS n')).first['n']
              as int;

      // Positive control: the first pass really does write. Without it a
      // regression that stopped `shared` being the same connection would make
      // the no-write assertion below pass vacuously.
      final beforeFirst = await totalChanges();
      await db.migrateM3uChannelIds('m3u-src');
      final afterFirst = await totalChanges();
      expect(afterFirst, greaterThan(beforeFirst));
      expect((await db.readChannels('m3u-src')).single.id, stableId);

      // Second pass: everything is already stable, so the probes short-circuit
      // and nothing is written.
      await db.migrateM3uChannelIds('m3u-src');
      expect(await totalChanges(), afterFirst);

      // …and the data is still intact.
      expect((await db.readChannels('m3u-src')).single.id, stableId);
      expect(await db.readFavoriteIds('m3u-src', ContentKind.live), {stableId});
      expect((await db.nowNext('m3u-src', now)).now[stableId]?.title, 'Now');
      await db.close();
    });

    test('a legacy favorite alone still triggers the migration', () async {
      // The channel cache can be empty (or already stable) while favorites and
      // EPG still carry legacy keys — the probe has to look at all three.
      final db = await AppDatabase.openAt(dbPath());
      const locator = 'http://example.invalid/live/2.ts';
      await db.setFavorite('m3u-src', ContentKind.live, locator, true);

      await db.migrateM3uChannelIds('m3u-src');

      expect(await db.readFavoriteIds('m3u-src', ContentKind.live), {
        stableM3uChannelId(locator),
      });
      await db.close();
    });

    test('a legacy programme key alone still triggers the migration', () async {
      final db = await AppDatabase.openAt(dbPath());
      const locator = 'http://example.invalid/live/3.ts';
      final now = DateTime.now();
      await db.replaceEpg('m3u-src', [
        Programme(
          channelId: locator,
          start: now.subtract(const Duration(minutes: 5)),
          stop: now.add(const Duration(minutes: 25)),
          title: 'Now',
        ),
      ]);

      await db.migrateM3uChannelIds('m3u-src');

      expect(
        (await db.nowNext(
          'm3u-src',
          now,
        )).now[stableM3uChannelId(locator)]?.title,
        'Now',
      );
      await db.close();
    });
  });

  group('AppDatabase batched favorites', () {
    test('clearFavorites removes only the given source and kind', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.setFavorite('a', ContentKind.live, '1', true);
      await db.setFavorite('a', ContentKind.movie, '2', true);
      await db.setFavorite('b', ContentKind.live, '3', true);

      await db.clearFavorites('a', ContentKind.live);

      expect(await db.readFavoriteIds('a', ContentKind.live), isEmpty);
      expect(await db.readFavoriteIds('a', ContentKind.movie), {'2'});
      expect(await db.readFavoriteIds('b', ContentKind.live), {'3'});
      await db.close();
    });

    test('setFavorites matches per-row setFavorite', () async {
      final db = await AppDatabase.openAt(dbPath());
      await db.setFavorites('a', ContentKind.live, ['1', '2', '2', '3']);
      expect(await db.readFavoriteIds('a', ContentKind.live), {'1', '2', '3'});

      // Upsert, exactly like setFavorite(..., true) on an existing row.
      await db.setFavorites('a', ContentKind.live, ['3', '4']);
      expect(await db.readFavoriteIds('a', ContentKind.live), {
        '1',
        '2',
        '3',
        '4',
      });

      await db.setFavorites('a', ContentKind.live, const []);
      expect(await db.readFavoriteIds('a', ContentKind.live), {
        '1',
        '2',
        '3',
        '4',
      });
      await db.close();
    });
  });

  group('LibraryRepository', () {
    test(
      'fetches from the source on a cold load, then serves from cache',
      () async {
        final db = await AppDatabase.openAt(dbPath());
        final source = _FakeSource();
        final repo = LibraryRepository(source: source, db: db);

        final cold = await repo.load();
        expect(cold.fromCache, isFalse);
        expect(cold.channels, hasLength(2));
        expect(source.channelCalls, 1);

        final warm = await repo.load();
        expect(warm.fromCache, isTrue);
        expect(warm.channels, hasLength(2));
        // The cache served the second load without touching the provider again.
        expect(source.channelCalls, 1);

        final forced = await repo.load(forceRefresh: true);
        expect(forced.fromCache, isFalse);
        expect(source.channelCalls, 2);
        await db.close();
      },
    );

    test('archiveProgrammes gates on archive and honours the window', () async {
      final db = await AppDatabase.openAt(dbPath());
      final repo = LibraryRepository(source: _FakeSource(), db: db);
      final now = DateTime.now();

      await db.replaceEpg('fake', [
        // Inside a 2-day window (yesterday) and outside it (a week ago).
        Programme(
          channelId: 'ch1',
          start: now.subtract(const Duration(days: 1, hours: 1)),
          stop: now.subtract(const Duration(days: 1)),
          title: 'Yesterday',
        ),
        Programme(
          channelId: 'ch1',
          start: now.subtract(const Duration(days: 7, hours: 1)),
          stop: now.subtract(const Duration(days: 7)),
          title: 'LastWeek',
        ),
      ]);

      // A non-archive channel never touches the guide.
      final none = await repo.archiveProgrammes(
        const Channel(id: 'ch1', name: 'One'),
      );
      expect(none, isEmpty);

      // A 2-day archive channel sees only the in-window programme.
      final within = await repo.archiveProgrammes(
        const Channel(id: 'ch1', name: 'One', archiveDays: 2),
      );
      expect(within.map((p) => p.title), ['Yesterday']);
      await db.close();
    });

    test('resolveArchive delegates to the source', () async {
      final db = await AppDatabase.openAt(dbPath());
      final repo = LibraryRepository(source: _FakeSource(), db: db);
      // _FakeSource has no catch-up, so the passthrough surfaces its throw.
      await expectLater(
        repo.resolveArchive(
          const Channel(id: 'ch1', name: 'One', archiveDays: 2),
          Programme(
            channelId: 'ch1',
            start: DateTime(2024),
            stop: DateTime(2024, 1, 1, 1),
            title: 'X',
          ),
        ),
        throwsUnsupportedError,
      );
      await db.close();
    });

    test('a success-empty EPG refresh clears stale programmes and advances the sync time', () async {
      final db = await AppDatabase.openAt(dbPath());
      final source = _FakeSource()..epgResult = const [];
      final repo = LibraryRepository(source: source, db: db);
      final now = DateTime.now();

      await db.replaceEpg('fake', [
        Programme(
          channelId: 'a',
          start: now.subtract(const Duration(minutes: 30)),
          stop: now.add(const Duration(minutes: 30)),
          title: 'Stale',
        ),
      ]);

      final beforeLoad = DateTime.now();
      await repo.load(forceRefresh: true);
      // `load` returns as soon as the channel list is ready; the guide
      // refreshes behind it.
      await repo.pendingEpgRefresh;

      final result = await db.nowNext('fake', now);
      expect(result.now, isEmpty);
      final synced = await db.lastEpgSynced('fake');
      expect(synced, isNotNull);
      expect(
        synced!.isAtSameMomentAs(beforeLoad) || synced.isAfter(beforeLoad),
        isTrue,
      );
      await db.close();
    });

    test('a failed EPG refresh retains cached programmes and does not advance the sync time', () async {
      final db = await AppDatabase.openAt(dbPath());
      final now = DateTime.now();

      // Seed the sources row first (replaceLibrary), then the good EPG —
      // replaceEpg's timestamp update is a no-op if the sources row is
      // absent, so order matters for a meaningful t0.
      await db.replaceLibrary(
        'fake',
        'Fake',
        const [Category(id: 'c1', title: 'News')],
        const [
          Channel(id: 'a', name: 'A', categoryId: 'c1'),
          Channel(id: 'b', name: 'B', categoryId: 'c1'),
        ],
      );
      await db.replaceEpg('fake', [
        Programme(
          channelId: 'a',
          start: now.subtract(const Duration(minutes: 30)),
          stop: now.add(const Duration(minutes: 30)),
          title: 'Good',
        ),
      ]);
      final t0 = await db.lastEpgSynced('fake');
      expect(t0, isNotNull);

      final source = _FakeSource()..epgThrow = Exception('epg fetch failed');
      final repo = LibraryRepository(source: source, db: db);

      // Forced refresh: the channel-library replace no longer clobbers
      // epg_synced_at, and the EPG fetch itself fails; load()'s outer catch
      // swallows the exception so the channel list still loads.
      await repo.load(forceRefresh: true);
      await repo.pendingEpgRefresh;

      // replaceEpg is never reached on a failed fetch, so the earlier
      // delete-then-insert never ran — the cached programme survives, and
      // the EPG sync timestamp is untouched.
      final result = await db.nowNext('fake', now);
      expect(result.now['a']?.title, 'Good');
      expect(await db.lastEpgSynced('fake'), t0);
      await db.close();
    });

    test('load returns the channel list without waiting for the guide', () async {
      // The whole point of the change: one extra guide used to add its download
      // and parse to the time the user spent looking at a spinner.
      final db = await AppDatabase.openAt(dbPath());
      final now = DateTime.now();
      final source = _FakeSource()
        ..epgGate = Completer<void>()
        ..epgResult = [
          Programme(
            channelId: 'a',
            start: now.subtract(const Duration(minutes: 5)),
            stop: now.add(const Duration(minutes: 55)),
            title: 'Late arrival',
          ),
        ];
      final repo = LibraryRepository(source: source, db: db);

      final snapshot = await repo.load(forceRefresh: true);
      expect(snapshot.channels, hasLength(2));
      await source.epgStarted.future;

      // Still in flight, and nothing about it reached the cache yet.
      expect((await db.nowNext('fake', now)).now, isEmpty);
      expect(repo.pendingEpgRefresh, isNotNull);

      source.epgGate!.complete();
      await repo.pendingEpgRefresh;

      expect((await db.nowNext('fake', now)).now['a']?.title, 'Late arrival');
      await db.close();
    });

    test('announces the guide once it lands, naming the source', () async {
      // The live list is already built by then, so it has to be told rather
      // than wait — otherwise it shows the previous guide until its next
      // one-minute poll.
      final db = await AppDatabase.openAt(dbPath());
      final announced = <String>[];
      final subscription = db.epgChanged.listen(announced.add);
      final repo = LibraryRepository(source: _FakeSource(), db: db);

      await repo.load(forceRefresh: true);
      await repo.pendingEpgRefresh;
      await pumpEventQueue();

      expect(announced, ['fake']);
      await subscription.cancel();
      await db.close();
    });

    test(
      'a fresh guide is not re-fetched, and reports nothing pending',
      () async {
        // `pendingEpgRefresh` is what the status line reads to say "updating
        // guide", so a load with no work to do must leave it null rather than
        // hand back an already-completed future.
        final db = await AppDatabase.openAt(dbPath());
        final source = _FakeSource();
        final repo = LibraryRepository(source: source, db: db);

        await repo.load(forceRefresh: true);
        await repo.pendingEpgRefresh;
        expect(source.epgStarted.isCompleted, isTrue);

        final second = LibraryRepository(source: _FakeSource(), db: db);
        await second.load();
        expect(second.pendingEpgRefresh, isNull);
        await db.close();
      },
    );

    test('a newer load supersedes the guide refresh still running', () async {
      // Two repositories, one database — the shape of a source switch. The
      // outgoing refresh is for a source the user has already left.
      final db = await AppDatabase.openAt(dbPath());
      final outgoing = _FakeSource()..epgGate = Completer<void>();
      final first = LibraryRepository(source: outgoing, db: db);
      await first.load(forceRefresh: true);
      await outgoing.epgStarted.future;

      final incoming = _FakeSource();
      final second = LibraryRepository(source: incoming, db: db);
      final loaded = second.load(forceRefresh: true);

      // The incoming source's channel list does not queue behind the outgoing
      // guide — that deadlock is what made the first attempt at this
      // unshippable.
      expect((await loaded).channels, hasLength(2));

      outgoing.epgGate!.complete();
      await first.pendingEpgRefresh;
      await second.pendingEpgRefresh;
      expect(db.epgIngest.isBusy, isFalse);
      await db.close();
    });

    test(
      'a failed refresh is recorded, and a later good one clears it',
      () async {
        // The verdict the live status line reads to say "guide unavailable".
        final db = await AppDatabase.openAt(dbPath());
        final source = _FakeSource()..epgThrow = StateError('guide refused');
        final repo = LibraryRepository(source: source, db: db);

        await repo.load(forceRefresh: true);
        await repo.pendingEpgRefresh;
        expect(repo.lastEpgRefreshFailed, isTrue);

        source.epgThrow = null;
        await repo.load(forceRefresh: true);
        await repo.pendingEpgRefresh;
        expect(repo.lastEpgRefreshFailed, isFalse);
        await db.close();
      },
    );

    test('a superseded refresh leaves the previous verdict standing', () async {
      // Cancelled is not an outcome. Recording one as a *success* cleared a
      // real failure verdict and took "guide unavailable" off the screen with
      // nothing actually fixed — which is what happened while `_ensureEpg`
      // returned normally on a cancelled token instead of throwing.
      final db = await AppDatabase.openAt(dbPath());
      final source = _FakeSource()..epgThrow = StateError('guide refused');
      final repo = LibraryRepository(source: source, db: db);

      await repo.load(forceRefresh: true);
      await repo.pendingEpgRefresh;
      expect(repo.lastEpgRefreshFailed, isTrue);

      // A second refresh, held inside `epg()` so a newer one can take the
      // coordinator's slot out from under it.
      source
        ..epgThrow = null
        ..epgGate = Completer<void>()
        ..epgReentered = Completer<void>();
      await repo.load(forceRefresh: true);
      await source.epgReentered!.future;

      // Awaiting the *load* is enough to know the slot changed hands: the
      // refresh is scheduled before `load` returns.
      final other = LibraryRepository(source: _FakeSource(), db: db);
      await other.load(forceRefresh: true);

      source.epgGate!.complete();
      await repo.pendingEpgRefresh;
      await other.pendingEpgRefresh;

      expect(repo.lastEpgRefreshFailed, isTrue);
      await db.close();
    });
  });
}

/// Yields [first], then throws — used to exercise `replaceEpg` rolling back a
/// partially-inserted batch when the source iterable fails mid-stream.
Iterable<Programme> _throwingProgrammes(Programme first) sync* {
  yield first;
  throw StateError('epg source failed mid-stream');
}

/// Minimal in-memory [Source] that records how often the heavy fetch runs.
class _FakeSource implements Source {
  int channelCalls = 0;

  @override
  String get id => 'fake';

  @override
  String get name => 'Fake';

  @override
  Future<void> connect() async {}

  @override
  Future<List<Category>> categories() async => const [
    Category(id: 'c1', title: 'News'),
  ];

  @override
  Future<List<Channel>> channels({String? categoryId}) async {
    channelCalls++;
    return const [
      Channel(id: 'a', name: 'A', categoryId: 'c1'),
      Channel(id: 'b', name: 'B', categoryId: 'c1'),
    ];
  }

  @override
  Future<StreamInfo> resolve(Channel channel) async =>
      const StreamInfo(url: 'http://stream');

  @override
  Future<StreamInfo> resolveArchive(
    Channel channel,
    Programme programme,
  ) async => throw UnsupportedError('no catch-up');

  /// Configurable EPG behaviour for tests; defaults preserve prior behaviour
  /// (a no-EPG source returning success-empty).
  List<Programme> epgResult = const [];
  Object? epgThrow;

  /// Held open to keep the guide fetch in flight, so a test can observe what
  /// `load()` does while the refresh has not finished.
  Completer<void>? epgGate;

  /// Completes the first time the guide fetch is entered.
  final Completer<void> epgStarted = Completer<void>();

  /// Completes when the guide fetch is next entered, if armed — re-armable,
  /// so a test can wait for a *second* refresh the way [epgStarted] waits for
  /// the first.
  Completer<void>? epgReentered;

  @override
  Future<List<Programme>> epg(List<Channel> channels) async {
    if (!epgStarted.isCompleted) epgStarted.complete();
    final reentered = epgReentered;
    if (reentered != null && !reentered.isCompleted) reentered.complete();
    if (epgGate != null) await epgGate!.future;
    if (epgThrow != null) throw epgThrow!;
    return epgResult;
  }

  @override
  Future<List<MediaCategory>> mediaCategories(ContentKind kind) async =>
      const [];

  @override
  Future<List<MediaItem>> mediaItems(
    ContentKind kind, {
    String? categoryId,
    MediaItem? parent,
    int? maxPages,
  }) async => const [];

  @override
  Future<MediaPage> mediaItemsPage(
    ContentKind kind, {
    String? categoryId,
    MediaItem? parent,
    int page = 1,
  }) async => MediaPage(items: const [], page: page, totalPages: page);

  @override
  Future<List<MediaItem>> searchMedia(
    ContentKind kind,
    String query, {
    String? categoryId,
  }) async => const [];

  @override
  Future<MediaItem> mediaDetails(MediaItem item) async => item;

  @override
  Future<StreamInfo> resolveMedia(MediaItem item) async =>
      throw UnsupportedError('not playable');

  @override
  Future<SubscriptionExpiry> subscriptionExpiry() async =>
      const SubscriptionExpiry.unknown();

  @override
  Future<void> dispose() async {}
}
