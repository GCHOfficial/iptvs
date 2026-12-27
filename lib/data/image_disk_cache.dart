import 'dart:convert';
import 'dart:io' as io;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_cache_manager/flutter_cache_manager.dart'
    hide FileSystem;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'diagnostics_log.dart';

/// Points `cached_network_image` at an index file that survives Windows
/// refusing a rename. Windows and Linux only: the other platforms keep their
/// image index in sqflite, not in this JSON file.
///
/// `JsonCacheInfoRepository` saves by writing `<index>.tmp` and renaming it
/// over the index, with no fallback. On the Microsoft Store build that rename
/// fails with `ERROR_ACCESS_DENIED` (5) or `ERROR_NOT_SAME_DEVICE` (17), so the
/// index was never saved, and every image fetched raised an error report: 77%
/// of all Sentry events by December 2026.
///
/// Same key and same path as `DefaultCacheManager`, so existing caches carry
/// over. Must finish before the first image loads; never throws, because an
/// image cache is no reason for the app not to start.
Future<void> installImageDiskCache() async {
  if (!io.Platform.isWindows && !io.Platform.isLinux) return;
  try {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    const key = DefaultCacheManager.key;
    CachedNetworkImageProvider.defaultCacheManager = _ImageDiskCacheManager(
      Config(
        key,
        repo: JsonCacheInfoRepository.withFile(
          resilientIndexFile(
            const LocalFileSystem(),
            p.join(dir.path, '$key.json'),
          ),
        ),
      ),
    );
  } catch (e) {
    DiagnosticsLog.instance.add('image', 'disk cache setup failed error=$e');
  }
}

/// `ImageCacheManager` is what `DefaultCacheManager` mixes in too.
class _ImageDiskCacheManager extends CacheManager with ImageCacheManager {
  _ImageDiskCacheManager(super.config);
}

/// The index file at [path] on [base], whose siblings (the `.tmp` the
/// repository creates through [File.fileSystem]) tolerate a refused rename.
@visibleForTesting
File resilientIndexFile(FileSystem base, String path) =>
    _ResilientFileSystem(base).file(path);

class _ResilientFileSystem extends ForwardingFileSystem {
  _ResilientFileSystem(super.delegate);

  /// The plain file, without the fallback behaviour.
  File delegateFile(String path) => delegate.file(path);

  @override
  File file(dynamic path) => _ResilientFile(this, delegate.file(path));
}

class _ResilientFile extends ForwardingFileSystemEntity<File, io.File>
    with ForwardingFile {
  _ResilientFile(this.fileSystem, this.delegate);

  @override
  final _ResilientFileSystem fileSystem;

  @override
  final io.File delegate;

  /// What the last [writeAsString] put on disk; null if that write failed.
  String? _written;

  static bool _loggedFallback = false;
  static bool _loggedFailure = false;

  @override
  File wrapFile(io.File delegate) =>
      _ResilientFile(fileSystem, delegate as File);

  @override
  Directory wrapDirectory(io.Directory delegate) => delegate as Directory;

  @override
  Link wrapLink(io.Link delegate) => delegate as Link;

  @override
  Future<File> writeAsString(
    String contents, {
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    _written = null;
    try {
      await delegate.writeAsString(
        contents,
        mode: mode,
        encoding: encoding,
        flush: flush,
      );
      _written = contents;
    } on io.FileSystemException catch (e) {
      _logFailure(e);
    }
    return this;
  }

  /// Renames, or failing that writes the same contents straight to [newPath].
  ///
  /// The direct write is not atomic, which is acceptable here: an unreadable
  /// index costs re-downloading artwork. It is skipped when the temp write
  /// failed (a full disk), because opening the index for writing would then
  /// truncate the last good one.
  @override
  Future<File> rename(String newPath) async {
    final contents = _written;
    if (contents == null) return this;
    try {
      await delegate.rename(newPath);
    } on io.FileSystemException catch (e) {
      if (!_loggedFallback) {
        _loggedFallback = true;
        DiagnosticsLog.instance.add(
          'image',
          'cache index rename refused errno=${e.osError?.errorCode}; '
              'writing it directly',
        );
      }
      try {
        await fileSystem
            .delegateFile(newPath)
            .writeAsString(contents, flush: true);
      } on io.FileSystemException catch (e) {
        _logFailure(e);
      }
    }
    return fileSystem.file(newPath);
  }

  /// Once per run: a persistent failure would otherwise log on every image.
  static void _logFailure(io.FileSystemException e) {
    if (_loggedFailure) return;
    _loggedFailure = true;
    DiagnosticsLog.instance.add(
      'image',
      'cache index not saved errno=${e.osError?.errorCode}',
    );
  }
}
