import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';

import 'diagnostics_log.dart';
import 'local_playlist_store.dart';

/// Whether this platform has a file dialog to open. An Android TV box may still
/// turn out to have none, which only asking reveals.
bool get playlistPickerSupported =>
    Platform.isAndroid ||
    Platform.isIOS ||
    Platform.isWindows ||
    Platform.isLinux;

const _channel = MethodChannel('iptvs/files');

/// Lets the user choose a playlist with the system file dialog, which also
/// reaches USB sticks and cloud drives, and stages a copy of it.
///
/// Null when the user backed out. Throws a [LocalPlaylistException] otherwise.
Future<StagedPlaylist?> pickPlaylistFile([
  LocalPlaylistStore store = const LocalPlaylistStore(),
]) async {
  final staging = await store.newStagingFile();
  final String? name;
  try {
    name = Platform.isAndroid
        ? await _channel.invokeMethod<String>('pickPlaylist', {
            'destination': staging.file.path,
            'maxBytes': LocalPlaylistStore.maxBytes,
          })
        : await _pickAndCopy(staging.file);
  } catch (e) {
    await store.discard(staging.id);
    if (e is LocalPlaylistException) rethrow;
    final code = e is PlatformException ? e.code : '${e.runtimeType}';
    DiagnosticsLog.instance.add('m3u', 'playlist pick failed: $code');
    throw switch (code) {
      'no_picker' => const LocalPlaylistException(
        'This device has no app for choosing files. '
        'Use "Send from another device" instead.',
      ),
      'too_large' => LocalPlaylistStore.tooLarge,
      _ => const LocalPlaylistException('Could not read that file.'),
    };
  }
  if (name == null) {
    await store.discard(staging.id);
    return null;
  }
  return store.validate(staging.id, name);
}

Future<String?> _pickAndCopy(File destination) async {
  final picked = await FileSelectorPlatform.instance.openFile(
    acceptedTypeGroups: [
      if (Platform.isIOS)
        // Files hands `.m3u` out under several types; the contents decide.
        const XTypeGroup(uniformTypeIdentifiers: ['public.data', 'public.text'])
      else ...const [
        XTypeGroup(label: 'Playlists', extensions: ['m3u', 'm3u8']),
        XTypeGroup(label: 'All files'),
      ],
    ],
  );
  if (picked == null) return null;
  final source = File(picked.path);
  if (await source.length() > LocalPlaylistStore.maxBytes) {
    throw LocalPlaylistStore.tooLarge;
  }
  // Read and written, not `File.copy`: a copy keeps a read-only original's
  // permissions, and the app has to be able to delete its own file later.
  await source.openRead().pipe(destination.openWrite());
  return picked.name;
}
