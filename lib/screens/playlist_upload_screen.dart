import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/diagnostics_share_server.dart';
import '../data/local_playlist_store.dart';
import '../data/playlist_upload_server.dart';
import '../theme.dart';
import '../widgets/lan_address_card.dart';

/// "Send from another device": shows an address to open on a phone, and pops
/// with the [StagedPlaylist] once one arrives.
///
/// Like the diagnostics share, the server lives only while this screen is
/// visible: it stops on dispose and when the app leaves the foreground.
class PlaylistUploadScreen extends StatefulWidget {
  const PlaylistUploadScreen({super.key, this.server});

  /// Injected by tests.
  final PlaylistUploadServer? server;

  @override
  State<PlaylistUploadScreen> createState() => _PlaylistUploadScreenState();
}

class _PlaylistUploadScreenState extends State<PlaylistUploadScreen>
    with WidgetsBindingObserver {
  late final PlaylistUploadServer _server =
      widget.server ?? PlaylistUploadServer();
  DiagnosticsShareHandle? _handle;
  bool _starting = true;
  bool _receiving = false;
  bool _failed = false;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _expiry?.cancel();
    unawaited(_server.stop());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _server.isRunning) {
      unawaited(_stop());
    }
  }

  Future<void> _start() async {
    setState(() {
      _starting = true;
      _failed = false;
      _handle = null;
    });
    try {
      final handle = await _server.start(
        onReceived: _received,
        onReceiving: (value) {
          if (mounted) setState(() => _receiving = value);
        },
      );
      if (!mounted) {
        unawaited(_server.stop());
        return;
      }
      _expiry?.cancel();
      _expiry = Timer(PlaylistUploadServer.lifetime, () => unawaited(_stop()));
      setState(() {
        _starting = false;
        _handle = handle;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _failed = true;
      });
    }
  }

  Future<void> _stop() async {
    _expiry?.cancel();
    await _server.stop();
    if (mounted) setState(() => _handle = null);
  }

  void _received(StagedPlaylist playlist) {
    if (!mounted) {
      unawaited(_server.store.discard(playlist.id));
      return;
    }
    Navigator.of(context).pop(playlist);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Send from another device')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: kSettingsMaxContentWidth,
            ),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: _body(),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _body() {
    if (_starting) {
      return const [
        Padding(
          padding: EdgeInsets.symmetric(vertical: 24),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    final addresses = _handle?.addresses ?? const [];
    if (addresses.isEmpty) {
      return [
        Text(
          _failed || _handle != null
              ? 'This device has no usable network connection. Connect it to '
                    'Wi-Fi or Ethernet and try again.'
              : 'The page has closed. Start again to get a new link.',
          style: const TextStyle(color: AppColors.textHi, height: 1.4),
        ),
        const SizedBox(height: 20),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            autofocus: true,
            onPressed: _start,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Start again'),
          ),
        ),
      ];
    }
    return [
      const Text(
        'On a phone or computer on the same network, scan the code or open the '
        'link, then choose your playlist file.',
        style: TextStyle(color: AppColors.textHi, height: 1.4),
      ),
      const SizedBox(height: 12),
      // Above the cards, so it is on screen whatever the list has scrolled to
      // when the phone starts sending.
      if (_receiving) ...[
        Semantics(
          liveRegion: true,
          child: const Text(
            'Receiving a file…',
            style: TextStyle(color: AppColors.textHi),
          ),
        ),
        const SizedBox(height: 8),
        const LinearProgressIndicator(minHeight: 2),
        const SizedBox(height: 12),
      ],
      for (final address in addresses) ...[
        LanAddressCard(
          address: address,
          autofocus: address == addresses.first,
          onCopy: () {
            Clipboard.setData(ClipboardData(text: address.url));
            ScaffoldMessenger.of(context)
                .showSnackBar(const SnackBar(content: Text('Link copied')));
          },
          qrLabel: 'QR code that opens the page for sending a playlist',
        ),
        const SizedBox(height: 12),
      ],
      const Text(
        'The file is sent over your local network without encryption. The page '
        'closes when the file arrives, or after 10 minutes.',
        style: TextStyle(color: AppColors.textLo, fontSize: 12, height: 1.35),
      ),
      const SizedBox(height: 20),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton(
          onPressed: () => Navigator.of(context).maybePop(),
          child: const Text('Cancel'),
        ),
      ),
    ];
  }
}
