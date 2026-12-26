import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../player/resource_counters.dart';
import 'diagnostics_log.dart';
import 'diagnostics_share_server.dart';
import 'local_playlist_store.dart';

/// A throwaway web page, served to the local network, that receives one
/// playlist file from a phone or computer.
///
/// It exists for televisions: many have no file dialog, and typing a URL with a
/// remote is what the user is trying to avoid. The protections are those of
/// [DiagnosticsShareServer] and for the same reasons: a random port, an
/// unguessable path compared in constant time, `Host:` restricted to IP
/// literals (checked first), no CORS, and a bounded lifetime. It differs in
/// accepting a body, so that is capped while it streams, one at a time, and the
/// server closes as soon as a file is accepted.
class PlaylistUploadServer {
  PlaylistUploadServer({
    this.store = const LocalPlaylistStore(),
    this.idleTimeout = const Duration(seconds: 30),
  });

  static const Duration lifetime = Duration(minutes: 10);

  final LocalPlaylistStore store;

  /// How long a stalled upload may hold the single slot.
  final Duration idleTimeout;

  HttpServer? _server;
  Timer? _expiry;
  bool _receiving = false;

  bool get isRunning => _server != null;

  /// Starts serving. [onReceiving] reports an upload starting and ending;
  /// [onReceived] is called once, with the accepted file.
  Future<DiagnosticsShareHandle> start({
    required void Function(StagedPlaylist playlist) onReceived,
    void Function(bool receiving)? onReceiving,
  }) async {
    await stop();
    final token = newShareToken();
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    ResourceCounters.incPlaylistUploadServers();
    _expiry = Timer(lifetime, () => unawaited(stop()));
    server.listen(
      (request) => _serve(request, token, onReceived, onReceiving),
      onError: (Object _) {},
      cancelOnError: false,
    );
    final addresses = await advertisedShareAddresses(server.port, token);
    DiagnosticsLog.instance.add(
      'share',
      'playlist upload start addresses=${addresses.length}',
    );
    return DiagnosticsShareHandle(
      port: server.port,
      token: token,
      addresses: addresses,
      expiresAt: DateTime.now().add(lifetime),
    );
  }

  /// Idempotent. [force] false lets the reply being written finish.
  Future<void> stop({bool force = true}) async {
    _expiry?.cancel();
    _expiry = null;
    final server = _server;
    _server = null;
    if (server == null) return;
    ResourceCounters.decPlaylistUploadServers();
    DiagnosticsLog.instance.add('share', 'playlist upload stop');
    await server.close(force: force);
  }

  Future<void> _serve(
    HttpRequest request,
    String token,
    void Function(StagedPlaylist) onReceived,
    void Function(bool)? onReceiving,
  ) async {
    try {
      if (!isIpLiteralHost(request.headers.value(HttpHeaders.hostHeader))) {
        return await _reply(request, HttpStatus.forbidden);
      }
      if (!constantTimeEquals(request.uri.path, '/$token')) {
        return await _reply(request, HttpStatus.notFound);
      }
      switch (request.method) {
        case 'GET':
          return await _reply(request, HttpStatus.ok, html: _page);
        case 'POST':
          break;
        default:
          return await _reply(request, HttpStatus.notFound);
      }
      if (_receiving) {
        return await _reply(
          request,
          HttpStatus.conflict,
          text: 'Another file is already being sent.',
        );
      }
      _receiving = true;
      onReceiving?.call(true);
      final StagedPlaylist playlist;
      try {
        playlist = await _receive(request);
      } on LocalPlaylistException catch (e) {
        return await _reply(
          request,
          HttpStatus.unprocessableEntity,
          text: e.message,
        );
      } finally {
        _receiving = false;
        onReceiving?.call(false);
      }
      if (_server == null) {
        // Stopped while the file was being checked: nobody is waiting for it.
        await store.discard(playlist.id);
        return;
      }
      await _reply(request, HttpStatus.ok, text: 'ok');
      unawaited(stop(force: false));
      onReceived(playlist);
    } catch (_) {
      // A phone locking its screen drops the connection mid-request. The page
      // stays up, so the user can simply send the file again.
    }
  }

  Future<StagedPlaylist> _receive(HttpRequest request) async {
    if (request.contentLength > LocalPlaylistStore.maxBytes) {
      throw LocalPlaylistStore.tooLarge;
    }
    final staging = await store.newStagingFile();
    final sink = staging.file.openWrite();
    var received = 0;
    try {
      await sink.addStream(
        request.timeout(idleTimeout).map((chunk) {
          received += chunk.length;
          if (received > LocalPlaylistStore.maxBytes) {
            throw LocalPlaylistStore.tooLarge;
          }
          return chunk;
        }),
      );
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      await store.discard(staging.id);
      rethrow;
    }
    return store.validate(
      staging.id,
      request.uri.queryParameters['name'] ?? '',
    );
  }

  Future<void> _reply(
    HttpRequest request,
    int status, {
    String? html,
    String? text,
  }) async {
    final response = request.response;
    final body = utf8.encode(html ?? text ?? '');
    response.statusCode = status;
    response.headers
      ..contentType = ContentType(
        'text',
        html == null ? 'plain' : 'html',
        charset: 'utf-8',
      )
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('X-Content-Type-Options', 'nosniff')
      ..set('Referrer-Policy', 'no-referrer')
      ..set('X-Frame-Options', 'DENY')
      ..set(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; "
            "script-src 'unsafe-inline'; connect-src 'self'",
      );
    response.contentLength = body.length;
    response.add(body);
    await response.close();
  }

  // No `accept` on the input: phones know no type for `.m3u` and would grey the
  // file out. The app checks the contents instead.
  static final String _page =
      '''
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Send a playlist</title>
<style>
body{margin:0;background:#0e0f13;color:#f2f3f7;font:17px/1.5 system-ui,sans-serif}
main{max-width:30rem;margin:0 auto;padding:2rem 1.25rem}
h1{font-size:1.4rem;margin:0 0 .5rem}
p{color:#b4b8c5}
input,button{box-sizing:border-box;width:100%;font:inherit;border-radius:12px;padding:.9rem}
input{background:#181a21;color:inherit;border:1px solid #3a3e4b;margin:1rem 0}
button{background:#6a5ae0;color:#fff;border:0;font-weight:600}
button:disabled{opacity:.5}
#s{min-height:3rem;color:#f2f3f7}
</style>
<main>
<h1>Send a playlist to IPTVS</h1>
<p>Choose an M3U or M3U8 file saved on this device.</p>
<input id="f" type="file" aria-label="Playlist file">
<button id="b" disabled>Send</button>
<p id="s" role="status"></p>
</main>
<script>
const f=document.getElementById('f'),b=document.getElementById('b'),s=document.getElementById('s');
f.onchange=()=>{b.disabled=!f.files.length;s.textContent=''};
b.onclick=()=>{
  const file=f.files[0];
  if(file.size>${LocalPlaylistStore.maxBytes}){s.textContent='That file is too large. Playlists can be up to 128 MB.';return}
  const x=new XMLHttpRequest();
  const failed=()=>{b.disabled=f.disabled=false;s.textContent='Could not send the file. Check that the page is still open on the other device, then try again.'};
  b.disabled=f.disabled=true;
  s.textContent='Sending…';
  x.upload.onprogress=e=>{if(e.lengthComputable)s.textContent=e.loaded<e.total?'Sending… '+Math.round(100*e.loaded/e.total)+'%':'Checking the file…'};
  x.onload=()=>{
    if(x.status===200){s.textContent='Done. Finish adding the playlist on the other device.';return}
    if(!x.responseText){failed();return}
    b.disabled=f.disabled=false;s.textContent=x.responseText;
  };
  x.onerror=failed;
  x.open('POST',location.pathname+'?name='+encodeURIComponent(file.name));
  x.send(file);
};
</script>
</html>
''';
}
