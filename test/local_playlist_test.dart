import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iptvs/data/app_database.dart';
import 'package:iptvs/data/cloud_sync.dart';
import 'package:iptvs/data/diagnostics_share_server.dart';
import 'package:iptvs/data/library_repository.dart';
import 'package:iptvs/data/local_playlist_store.dart';
import 'package:iptvs/data/net.dart';
import 'package:iptvs/data/playlist_upload_server.dart';
import 'package:iptvs/data/source_store.dart';
import 'package:iptvs/player/resource_counters.dart';
import 'package:iptvs/screens/playlist_upload_screen.dart';
import 'package:iptvs/screens/sources_screen.dart';
import 'package:iptvs/sources/m3u_upgrade.dart';
import 'package:iptvs/sources/source.dart';
import 'package:iptvs/sources/source_config.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

String playlist(List<String> names) => [
  '#EXTM3U',
  for (final n in names) ...['#EXTINF:-1 group-title="G",$n', 'http://h/$n.ts'],
].join('\n');

SourceConfig local(String file, {String id = 'src'}) => SourceConfig(
  id: id,
  kind: SourceKind.m3u,
  label: 'Mine',
  fields: {kLocalPlaylistField: file, kLocalPlaylistNameField: 'mine.m3u'},
);

void main() {
  const store = LocalPlaylistStore();
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('iptvs-playlists');
    LocalPlaylistStore.debugDirectory = dir;
  });
  tearDown(() {
    LocalPlaylistStore.debugDirectory = null;
    dir.deleteSync(recursive: true);
  });

  List<String> files() => [
    for (final f in dir.listSync()) f.uri.pathSegments.last,
  ];

  Future<StagedPlaylist> stage(String content, [String name = 'a.m3u']) async {
    final staging = await store.newStagingFile();
    await staging.file.writeAsString(content);
    return store.validate(staging.id, name);
  }

  Future<String> import(List<String> names) async {
    final staged = await stage(playlist(names));
    await store.commit(staged.id);
    return staged.id;
  }

  group('store', () {
    test('counts channels and keeps only the file name', () async {
      final staged = await stage(playlist(['a', 'b']), '/media/usb\\My TV.m3u');
      expect(staged.channels, 2);
      expect(staged.name, 'My TV.m3u');
    });

    test('refuses files that are not playlists and leaves nothing', () async {
      for (final bad in ['', 'hello', '#EXTM3U\n#EXTINF:-1,x\nmusic/x.mp3']) {
        await expectLater(
          stage(bad),
          throwsA(isA<LocalPlaylistException>()),
          reason: bad,
        );
      }
      expect(files(), isEmpty);
    });

    test('commit can be repeated; abandoned imports are cleared', () async {
      final kept = await stage(playlist(['a']));
      await store.commit(kept.id);
      await store.commit(kept.id);
      await stage(playlist(['b']));
      await store.discardAbandoned();
      expect(files(), ['${kept.id}.m3u']);
    });

    test('an id can never reach outside the directory', () async {
      final outside = File('${dir.path}/../iptvs-outside.m3u')
        ..writeAsStringSync('x');
      addTearDown(outside.deleteSync);
      await expectLater(
        store.open('../iptvs-outside'),
        throwsA(isA<LocalPlaylistException>()),
      );
      await store.deleteUnused([local('../iptvs-outside')]);
      expect(outside.existsSync(), isTrue);
    });

    test('deleteUnused spares a file another source still uses', () async {
      final a = await import(['a']);
      final b = await import(['b']);
      await store.deleteUnused([local(a), local(b)], kept: [local(b)]);
      expect(files(), ['$b.m3u']);
    });
  });

  group('source', () {
    test('loads channels from the file', () async {
      final config = local(await import(['One', 'Two']));
      expect(sourceCredentialsMissing(config), isFalse);
      expect(couldBeXtreamPanel(config), isFalse);
      final source = SourceConfig.fromJson(
        jsonDecode(jsonEncode(config.toJson())) as Map<String, dynamic>,
      ).build();
      addTearDown(source.dispose);
      final channels = await source.channels();
      expect(channels.map((c) => c.name), ['One', 'Two']);
      expect((await source.resolve(channels.first)).url, 'http://h/One.ts');
      expect(
        (await source.subscriptionExpiry()).kind,
        SubscriptionExpiryKind.unknown,
      );
    });

    test('a missing file says what to do', () async {
      final source = local('0' * 32).build();
      addTearDown(source.dispose);
      Object? error;
      try {
        await source.channels();
      } catch (e) {
        error = e;
      }
      expect(sourceLoadErrorMessage(error!), contains('choose the file again'));
    });

    test('replacing the file is read, not hidden by the cache', () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      FlutterSecureStorage.setMockInitialValues({});
      final db = await AppDatabase.openAt('${dir.path}/t.db');
      addTearDown(db.close);
      Future<List<String>> load(String file) async {
        final source = local(file).build();
        final repo = LibraryRepository(source: source, db: db);
        final snap = await repo.load();
        await repo.pendingEpgRefresh;
        await source.dispose();
        return [for (final c in snap.channels) c.name];
      }

      final first = await import(['Old']);
      final second = await import(['New']);
      expect(await load(first), ['Old']);
      expect(await load(second), ['Old'], reason: 'served from the cache');
      await db.invalidateChannels('src');
      expect(await load(second), ['New']);
    });

    test('never pushed to the cloud', () {
      const url = SourceConfig(
        id: 'u',
        kind: SourceKind.m3u,
        label: 'URL',
        fields: {'playlistUrl': 'http://h/l.m3u'},
      );
      expect(pushableSources([local('0' * 32), url]), [url]);
    });
  });

  group('upload server', () {
    late PlaylistUploadServer server;
    late Uri uri;
    final received = <StagedPlaylist>[];
    final client = HttpClient();

    setUp(() async {
      received.clear();
      server = PlaylistUploadServer();
      final handle = await server.start(onReceived: received.add);
      uri = Uri.parse('http://127.0.0.1:${handle.port}/${handle.token}');
    });
    tearDown(() => server.stop());
    tearDownAll(() => client.close(force: true));

    Future<(int, String)> send(
      String method,
      Uri target, {
      String? body,
      String? host,
    }) async {
      final request = await client.openUrl(method, target);
      if (host != null) request.headers.set(HttpHeaders.hostHeader, host);
      if (body != null) request.add(utf8.encode(body));
      final response = await request.close();
      return (response.statusCode, await utf8.decodeStream(response));
    }

    test('serves the page, takes one file, then closes', () async {
      expect(ResourceCounters.playlistUploadServers, 1);
      final (pageStatus, page) = await send('GET', uri);
      expect(pageStatus, 200);
      expect(page, contains('type="file"'));

      final (status, _) = await send(
        'POST',
        uri.replace(queryParameters: {'name': 'Été.m3u'}),
        body: playlist(['a', 'b', 'c']),
      );
      expect(status, 200);
      await pumpEventQueue();
      expect(received.single.name, 'Été.m3u');
      expect(received.single.channels, 3);
      expect(server.isRunning, isFalse);
      expect(ResourceCounters.playlistUploadServers, 0);
    });

    test('explains a bad file and stays open for another', () async {
      final (status, message) = await send('POST', uri, body: 'nope');
      expect(status, 422);
      expect(message, contains('No channels found'));
      expect(files(), isEmpty);
      expect((await send('POST', uri, body: playlist(['a']))).$1, 200);
    });

    test('refuses a wrong path, a rebound host and other methods', () async {
      final body = playlist(['a']);
      expect((await send('POST', uri.replace(path: '/x'), body: body)).$1, 404);
      expect((await send('POST', uri, body: body, host: 'evil.test')).$1, 403);
      expect((await send('PUT', uri, body: body)).$1, 404);
      expect(received, isEmpty);
      expect(files(), isEmpty);
    });

    test(
      'an upload cut off half way leaves nothing and frees the slot',
      () async {
        final socket = await Socket.connect('127.0.0.1', uri.port);
        socket.write(
          'POST ${uri.path} HTTP/1.1\r\nHost: 127.0.0.1\r\n'
          'Content-Length: 1000\r\n\r\n#EXTM3U\n',
        );
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect((await send('POST', uri, body: playlist(['a']))).$1, 409);
        socket.destroy();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(files(), isEmpty);
        expect((await send('POST', uri, body: playlist(['a']))).$1, 200);
      },
    );
  });

  group('form', () {
    setUp(() => FlutterSecureStorage.setMockInitialValues({}));

    Future<void> pump(WidgetTester tester, {SourceConfig? existing}) async {
      tester.view.physicalSize = const Size(960, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: EditSourceScreen(store: SourceStore(), existing: existing),
        ),
      );
      await tester.pump();
    }

    testWidgets('an existing URL source is not offered a file', (tester) async {
      await pump(
        tester,
        existing: const SourceConfig(
          id: 'u',
          kind: SourceKind.m3u,
          label: 'URL',
          fields: {'playlistUrl': 'http://h/l.m3u'},
        ),
      );
      expect(find.text('Playlist URL'), findsOneWidget);
      expect(find.text('Send from another device'), findsNothing);
    });

    // Real file I/O, so each step lets the real event loop run until [done].
    Future<void> until(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 250; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (done()) return;
      }
      fail('timed out');
    }

    bool shows(String text) => find.text(text).evaluate().isNotEmpty;
    bool idle() => find.byType(LinearProgressIndicator).evaluate().isEmpty;

    testWidgets('choose, cancel a second choice, save, then replace', (
      tester,
    ) async {
      final picker = _FakePicker();
      FileSelectorPlatform.instance = picker;
      final usb = Directory('${dir.path}/usb')..createSync();
      String original(String name, List<String> channels) => (File(
        '${usb.path}/$name',
      )..writeAsStringSync(playlist(channels))).path;
      List<String> copies() => [
        for (final f in files())
          if (f.isNotEmpty) f,
      ];

      await pump(tester);
      await tester.tap(find.text('STALKER'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('M3U').last);
      await tester.pumpAndSettle();
      expect(find.text('Playlist URL'), findsOneWidget);

      picker.next = original('My TV.m3u', ['a', 'b']);
      await tester.tap(find.text('Choose file'));
      await until(tester, () => shows('My TV.m3u · 2 channels'));
      expect(find.text('My TV.m3u · 2 channels'), findsOneWidget);
      expect(find.text('Playlist URL'), findsNothing);

      picker.next = null;
      await tester.tap(find.text('Replace file'));
      await until(tester, idle);
      expect(find.text('My TV.m3u · 2 channels'), findsOneWidget);

      await tester.tap(find.text('Save source'));
      await until(
        tester,
        () => find.byType(EditSourceScreen).evaluate().isEmpty,
      );
      final saved = (await SourceStore().list()).single;
      expect(saved.label, 'My TV');
      expect(saved.fields.containsKey('playlistUrl'), isFalse);
      expect(copies(), ['${saved.localPlaylistId}.m3u']);

      await tester.pumpWidget(const SizedBox());
      await pump(tester, existing: saved);
      picker.next = original('Newer.m3u', ['c']);
      await tester.tap(find.text('Replace file'));
      await until(tester, () => shows('Newer.m3u · 1 channel'));
      await tester.tap(find.text('Save source'));
      await until(
        tester,
        () => find.byType(EditSourceScreen).evaluate().isEmpty,
      );
      final replaced = (await SourceStore().list()).single;
      expect(replaced.id, saved.id);
      expect(replaced.label, 'My TV');
      expect(replaced.localPlaylistName, 'Newer.m3u');
      expect(copies(), ['${replaced.localPlaylistId}.m3u']);
    });

    testWidgets('leaving without saving deletes the copy', (tester) async {
      final picker = _FakePicker();
      FileSelectorPlatform.instance = picker;
      final original = await tester.runAsync(() async {
        final usb = await Directory.systemTemp.createTemp('iptvs-usb');
        return File('${usb.path}/x.m3u').writeAsString(playlist(['a']));
      });
      addTearDown(() => original!.parent.deleteSync(recursive: true));
      await pump(tester, existing: local('0' * 32));
      picker.next = original!.path;
      await tester.tap(find.text('Replace file'));
      await until(tester, () => shows('x.m3u · 1 channel'));
      expect(files(), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      await until(tester, () => files().isEmpty);
      expect(files(), isEmpty);
      expect(original.existsSync(), isTrue);
    });

    testWidgets('an unrelated edit keeps the imported file', (tester) async {
      final config = local('0' * 32);
      await pump(tester, existing: config);
      expect(find.text('mine.m3u'), findsOneWidget);
      expect(find.text('Playlist URL'), findsNothing);
      expect(find.text('Replace file'), findsOneWidget);

      await tester.tap(find.text('Save source'));
      await tester.pumpAndSettle();
      final saved = (await SourceStore().list()).single;
      expect(saved.localPlaylistId, config.localPlaylistId);
      expect(saved.localPlaylistName, 'mine.m3u');
    });
  });

  testWidgets('the upload screen returns the file it receives', (tester) async {
    final server = _FakeUploadServer();
    StagedPlaylist? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => PlaylistUploadScreen(server: server),
              ),
            ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('http://192.168.1.5:4000/t'), findsOneWidget);
    // A remote needs something focused to scroll from.
    expect(FocusManager.instance.primaryFocus?.context, isNotNull);

    server.receiving!(true);
    await tester.pump();
    expect(find.text('Receiving a file…'), findsOneWidget);

    server.receiving!(false);
    server.received!(const StagedPlaylist(id: 'x', name: 'n', channels: 1));
    await tester.pumpAndSettle();
    expect(result?.name, 'n');
    expect(find.text('go'), findsOneWidget);
    expect(server.stops, greaterThan(0));
  });
}

class _FakeUploadServer extends PlaylistUploadServer {
  void Function(StagedPlaylist)? received;
  void Function(bool)? receiving;
  int stops = 0;

  @override
  Future<DiagnosticsShareHandle> start({
    required void Function(StagedPlaylist playlist) onReceived,
    void Function(bool receiving)? onReceiving,
  }) async {
    received = onReceived;
    receiving = onReceiving;
    return DiagnosticsShareHandle(
      port: 4000,
      token: 't',
      addresses: const [
        DiagnosticsShareAddress(
          label: 'Wi-Fi',
          host: '192.168.1.5',
          url: 'http://192.168.1.5:4000/t',
        ),
      ],
      expiresAt: DateTime.now().add(const Duration(minutes: 10)),
    );
  }

  @override
  Future<void> stop({bool force = true}) async => stops++;
}

class _FakePicker extends FileSelectorPlatform {
  String? next;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => next == null ? null : XFile(next!);
}
