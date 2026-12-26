import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../sources/m3u_source.dart' show countPlaylistChannels;
import '../sources/source_config.dart';
import 'diagnostics_log.dart';
import 'net.dart';

/// Why an import was refused. [message] is written for the user and never
/// carries a path or file content.
class LocalPlaylistException implements Exception {
  const LocalPlaylistException(this.message);
  final String message;

  @override
  String toString() => 'LocalPlaylistException: $message';
}

/// An imported file that no saved source refers to yet.
class StagedPlaylist {
  const StagedPlaylist({
    required this.id,
    required this.name,
    required this.channels,
  });

  /// What a source stores (`SourceConfig.localPlaylistId`).
  final String id;

  /// The file's own name, for display only.
  final String name;
  final int channels;
}

/// The app's own copies of playlists the user imported from a file.
///
/// A copy, because the original is usually on a USB stick or behind a
/// permission that does not outlive the picker. Sources refer to a copy by an
/// opaque id rather than a path: iOS moves the app's container between
/// versions, and an id that is only ever 32 hex digits cannot be made to point
/// outside this directory by whatever a config arrives carrying.
///
/// An import is **staged** (`<id>.tmp`) until the form that asked for it is
/// saved, so cancelling the form leaves nothing behind.
class LocalPlaylistStore {
  const LocalPlaylistStore();

  /// Same ceiling as a downloaded playlist.
  static int get maxBytes => kPlaylistWorkload.maximumBodyBytes;

  @visibleForTesting
  static Directory? debugDirectory;

  static final _idRe = RegExp(r'^[0-9a-f]{32}$');

  Future<Directory> _dir() async {
    final dir =
        debugDirectory ??
        Directory(
          p.join((await getApplicationSupportDirectory()).path, 'playlists'),
        );
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<File> _file(String id, String extension) async {
    if (!_idRe.hasMatch(id)) {
      throw const LocalPlaylistException('This playlist file is not valid.');
    }
    return File(p.join((await _dir()).path, '$id.$extension'));
  }

  /// Clears imports nobody saved, left by an app that was killed. Call when a
  /// form opens, never while one may be holding an import.
  Future<void> discardAbandoned() async {
    await for (final entry in (await _dir()).list()) {
      if (entry is File && entry.path.endsWith('.tmp')) await _remove(entry);
    }
  }

  /// A fresh place to write an import.
  Future<({String id, File file})> newStagingFile() async {
    final random = Random.secure();
    final id = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    return (id: id, file: await _file(id, 'tmp'));
  }

  /// Checks a file written to [newStagingFile]. Deletes it and throws a
  /// [LocalPlaylistException] when it is not a playlist the app can play.
  Future<StagedPlaylist> validate(String id, String name) async {
    final file = await _file(id, 'tmp');
    try {
      final length = await file.length();
      if (length == 0) {
        throw const LocalPlaylistException('That file is empty.');
      }
      if (length > maxBytes) throw tooLarge;
      final channels = await compute(countPlaylistChannels, file.path);
      if (channels == 0) {
        throw const LocalPlaylistException(
          'No channels found in that file. Choose an M3U or M3U8 playlist.',
        );
      }
      DiagnosticsLog.instance.add(
        'm3u',
        'playlist imported bytes=$length channels=$channels',
      );
      return StagedPlaylist(
        id: id,
        name: displayName(name),
        channels: channels,
      );
    } catch (_) {
      await _remove(file);
      rethrow;
    }
  }

  static const tooLarge = LocalPlaylistException(
    'That file is too large. Playlists can be up to 128 MB.',
  );

  /// Makes a staged import permanent. Safe to repeat, so a save that failed
  /// afterwards can be retried.
  Future<void> commit(String id) async {
    final target = await _file(id, 'm3u');
    if (await target.exists()) return;
    await (await _file(id, 'tmp')).rename(target.path);
  }

  /// Drops an import that will not be saved, committed or not.
  Future<void> discard(String id) async {
    await _remove(await _file(id, 'tmp'));
    await _remove(await _file(id, 'm3u'));
  }

  /// The saved copy, or a [LocalPlaylistException] if it has gone.
  Future<File> open(String id) async {
    final file = await _file(id, 'm3u');
    if (await file.exists()) return file;
    throw const LocalPlaylistException(
      'The imported playlist file is missing. '
      'Edit this source and choose the file again.',
    );
  }

  /// Deletes the copies [removed] used, except any that [kept] still uses.
  Future<void> deleteUnused(
    Iterable<SourceConfig> removed, {
    Iterable<SourceConfig> kept = const [],
  }) async {
    final keep = {for (final c in kept) c.localPlaylistId};
    for (final id in {for (final c in removed) c.localPlaylistId}) {
      if (id == null || keep.contains(id) || !_idRe.hasMatch(id)) continue;
      await _remove(await _file(id, 'm3u'));
    }
  }

  Future<void> _remove(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (e) {
      // Left-over bytes are not worth failing the user's action for.
      DiagnosticsLog.instance.add(
        'm3u',
        'playlist copy not deleted: ${e.osError?.errorCode}',
      );
    }
  }

  /// The last path segment of [name], without control characters, bounded.
  @visibleForTesting
  static String displayName(String name) {
    final base = name
        .split(RegExp(r'[/\\]'))
        .last
        .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
        .trim();
    if (base.isEmpty) return 'playlist.m3u';
    return base.length > 120 ? base.substring(0, 120) : base;
  }
}
