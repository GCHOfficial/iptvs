// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../data/diagnostics_share_server.dart';
import '../theme.dart';

/// One advertised address: its name, the URL in full, a QR of it, and Copy.
///
/// The QR is what makes this usable from a sofa — nobody types
/// `http://192.168.1.42:51873/9f2c…` off a television correctly — but the
/// printed URL stays beside it, because a scan fails exactly where a QR is
/// most wanted (a lit panel across a room, through glare).
class LanAddressCard extends StatelessWidget {
  const LanAddressCard({
    super.key,
    required this.address,
    required this.onCopy,
    required this.qrLabel,
    this.autofocus = false,
  });

  final DiagnosticsShareAddress address;
  final VoidCallback onCopy;
  final bool autofocus;

  /// What the QR opens, for screen readers.
  final String qrLabel;

  static const double _qrSide = 150;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.panel,
        borderRadius: BorderRadius.circular(AppRadius.tile),
        border: Border.all(color: AppColors.line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              address.label,
              style: const TextStyle(
                color: AppColors.textHi,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            // Plain `Text`: `SelectableText` builds a read-only `EditableText`,
            // which is a focus target that eats arrow keys to move a caret —
            // the D-pad trap CLAUDE.md bans from a TV-facing screen. "Copy
            // link" below is the affordance, on every input device.
            Text(
              address.url,
              style: const TextStyle(
                color: AppColors.textLo,
                fontSize: 12,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 12),
            Center(
              child: _UrlQr(url: address.url, label: qrLabel),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              autofocus: autofocus,
              onPressed: onCopy,
              icon: const Icon(Icons.copy_outlined, size: 18),
              label: const Text('Copy link'),
            ),
          ],
        ),
      ),
    );
  }
}

/// A QR of one share URL.
///
/// Same two rules `PairingQrView` documents: an explicitly white plate with
/// black modules (the default transparent background is unscannable on this
/// dark card), and a length bound ahead of the encode, because
/// `QrValidator.validate` reports *valid* for a payload that then throws
/// inside the painter. A share URL is ~45 characters, so the bound only ever
/// fires on something that has gone wrong upstream.
class _UrlQr extends StatelessWidget {
  const _UrlQr({required this.url, required this.label});

  final String url;
  final String label;

  static const int _maxLength = 200;
  static const double _side = LanAddressCard._qrSide;

  @override
  Widget build(BuildContext context) {
    if (url.isEmpty || url.length > _maxLength) return const SizedBox.shrink();
    final validation = QrValidator.validate(
      data: url,
      errorCorrectionLevel: QrErrorCorrectLevel.M,
    );
    if (!validation.isValid) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
      ),
      child: SizedBox.square(
        dimension: _side,
        child: QrImageView(
          data: url,
          size: _side,
          padding: EdgeInsets.zero,
          errorCorrectionLevel: QrErrorCorrectLevel.M,
          backgroundColor: Colors.white,
          eyeStyle: const QrEyeStyle(
            eyeShape: QrEyeShape.square,
            color: Colors.black,
          ),
          dataModuleStyle: const QrDataModuleStyle(
            dataModuleShape: QrDataModuleShape.square,
            color: Colors.black,
          ),
          semanticsLabel: label,
        ),
      ),
    );
  }
}
