import 'dart:convert';
import 'dart:io' as io;

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart'
    hide FileSystem;
import 'package:flutter_test/flutter_test.dart';
import 'package:iptvs/data/image_disk_cache.dart';

/// Real files on disk, with the two failures Windows produces switched on.
class _FaultyFs extends ForwardingFileSystem {
  _FaultyFs() : super(const LocalFileSystem());
  bool refuseRename = false;
  bool diskFull = false;

  @override
  File file(dynamic path) => _FaultyFile(this, delegate.file(path));
}

class _FaultyFile extends ForwardingFileSystemEntity<File, io.File>
    with ForwardingFile {
  _FaultyFile(this.fileSystem, this.delegate);
  @override
  final _FaultyFs fileSystem;
  @override
  final io.File delegate;
  @override
  File wrapFile(io.File d) => _FaultyFile(fileSystem, d as File);
  @override
  Directory wrapDirectory(io.Directory d) => d as Directory;
  @override
  Link wrapLink(io.Link d) => d as Link;

  @override
  Future<File> rename(String newPath) {
    if (fileSystem.refuseRename) {
      throw io.FileSystemException('rename', path, const io.OSError('no', 17));
    }
    return super.rename(newPath);
  }

  @override
  Future<File> writeAsString(
    String contents, {
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    if (fileSystem.diskFull) {
      throw io.FileSystemException(
        'write',
        path,
        const io.OSError('full', 112),
      );
    }
    await delegate.writeAsString(contents, mode: mode, flush: flush);
    return this;
  }
}

CacheObject _object(String url) =>
    CacheObject(url, relativePath: 'a.png', validTill: DateTime(2030));

void main() {
  late io.Directory dir;
  late _FaultyFs fs;
  late String index;
  late List<FlutterErrorDetails> reported;
  final original = FlutterError.onError;

  setUp(() async {
    dir = await io.Directory.systemTemp.createTemp('image_cache');
    fs = _FaultyFs();
    index = '${dir.path}/index.json';
    reported = [];
    FlutterError.onError = reported.add;
  });
  tearDown(() async {
    FlutterError.onError = original;
    await dir.delete(recursive: true);
  });

  Future<JsonCacheInfoRepository> open({bool resilient = true}) async {
    final repo = JsonCacheInfoRepository.withFile(
      resilient ? resilientIndexFile(fs, index) : fs.file(index),
    );
    await repo.open();
    return repo;
  }

  test(
    'the stock repository loses the index when a rename is refused',
    () async {
      fs.refuseRename = true;
      await (await open(resilient: false)).insert(_object('http://x/a.png'));
      expect(reported, isNotEmpty);
      expect(io.File(index).existsSync(), isFalse);
    },
  );

  test('a refused rename still saves the index, and reports nothing', () async {
    fs.refuseRename = true;
    final repo = await open();
    await repo.insert(_object('http://x/a.png'));
    await repo.insert(_object('http://x/b.png'));
    final reopened = await open();
    expect(await reopened.get('http://x/a.png'), isNotNull);
    expect(await reopened.get('http://x/b.png'), isNotNull);
    expect(reported, isEmpty);
  });

  test('the normal path still renames, leaving no temp file', () async {
    await (await open()).insert(_object('http://x/a.png'));
    expect(await (await open()).get('http://x/a.png'), isNotNull);
    expect(io.File('$index.tmp').existsSync(), isFalse);
    expect(reported, isEmpty);
  });

  test('a full disk keeps the last good index, and reports nothing', () async {
    final repo = await open();
    await repo.insert(_object('http://x/a.png'));
    fs.diskFull = true;
    await repo.insert(_object('http://x/b.png'));
    fs.diskFull = false;
    final reopened = await open();
    expect(await reopened.get('http://x/a.png'), isNotNull);
    expect(await reopened.get('http://x/b.png'), isNull);
    expect(reported, isEmpty);
  });
}
