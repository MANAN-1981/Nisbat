// lib/features/pairing/screens/qr_scan_screen.dart

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_code_scanner/qr_code_scanner.dart';

import '../../../data/local/hive_service.dart';
import '../../../domain/entities/contact_model.dart';
import '../../../services/p2p_service.dart';
import '../../../services/peer_session.dart';
import '../../chat/screens/chat_screen.dart';

class QRScanScreen extends StatefulWidget {
  const QRScanScreen({super.key});

  @override
  State<QRScanScreen> createState() => _QRScanScreenState();
}

class _QRScanScreenState extends State<QRScanScreen> {
  final GlobalKey _qrKey = GlobalKey(debugLabel: 'contact_qr');
  QRViewController? _controller;
  bool _handled = false;

  @override
  void reassemble() {
    super.reassemble();
    if (Theme.of(context).platform == TargetPlatform.android) {
      _controller?.pauseCamera();
    }
    _controller?.resumeCamera();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _closeScanner() async {
    await _controller?.pauseCamera();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, _) async {
        if (!didPop) {
          await _closeScanner();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Scan contact QR'),
          backgroundColor: colorScheme.surface,
          foregroundColor: colorScheme.onSurface,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _closeScanner,
          ),
        ),
        body: Stack(
          children: <Widget>[
            QRView(
              key: _qrKey,
              formatsAllowed: const <BarcodeFormat>[BarcodeFormat.qrcode],
              onQRViewCreated: _onQRViewCreated,
              overlay: QrScannerOverlayShape(
                borderColor: colorScheme.primary,
                borderRadius: 12,
                borderLength: 28,
                borderWidth: 8,
                cutOutSize: 240,
              ),
            ),
            Center(
              child: Container(
                width: 240,
                height: 240,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: colorScheme.primary, width: 2),
                ),
              ),
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        'Scan a Nisbat contact QR to connect',
                        style: textTheme.bodyMedium,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _onQRViewCreated(QRViewController controller) {
    _controller = controller;
    controller.scannedDataStream.listen((Barcode scanData) async {
      if (_handled) {
        return;
      }
      final String? code = scanData.code;
      if (code == null || code.isEmpty || !code.startsWith('NISBAT:')) {
        return;
      }
      await _handleCode(code);
    });
  }

  Future<void> _handleCode(String code) async {
    if (!mounted || _handled) return;
    _handled = true;
    final messenger = ScaffoldMessenger.of(context);
    final p2p = context.read<P2PService>();
    final hive = context.read<HiveService>();
    final invite = PeerSession.parseInvite(code);
    try {
      await _controller?.pauseCamera();
      if (!mounted) return;
      if (invite == null) {
        return _retryScan('Update both phones and open a new contact QR.');
      }
      await p2p.ensureSignedIn();
      if (!mounted) return;
      final me = p2p.myPeerId!;
      if (me == invite.owner) {
        return _retryScan('This is your own code. Scan your contact’s QR.');
      }
      await p2p.session!.join(me, invite.owner, invite.code);
    } catch (error) {
      return _retryScan(pairingError(error, scanning: true));
    }
    if (!mounted) return;

    // The invite is consumed. ChatScreen manages WebRTC retries independently.
    final existing = hive.contactsBox.get(invite.owner);
    final contact = existing ??
        ContactModel(
          peerId: invite.owner,
          publicKeyBase64: '',
          nickname: 'Contact ${invite.owner.substring(0, 6)}',
          lastSeen: DateTime.now().millisecondsSinceEpoch,
        );
    if (existing == null) {
      try {
        await hive.saveContact(contact);
      } catch (_) {
        if (!mounted) return;
        messenger.showSnackBar(const SnackBar(
            content: Text(
                'Paired, but the contact could not be saved. Check storage and reopen Nisbat.')));
        Navigator.of(context).pop();
        return;
      }
    }
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => ChatScreen(contact: contact)),
    );
  }

  Future<void> _retryScan(String message) async {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
    // Avoid immediately submitting the same expired code on every frame.
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!mounted) return;
    try {
      await _controller?.resumeCamera();
      _handled = false;
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(
            const SnackBar(content: Text('Reopen the scanner to retry.')));
      }
    }
  }
}
