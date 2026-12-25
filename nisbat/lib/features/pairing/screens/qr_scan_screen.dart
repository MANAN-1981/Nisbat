// lib/features/pairing/screens/qr_scan_screen.dart

import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_code_scanner/qr_code_scanner.dart';

import '../../../data/local/hive_service.dart';
import '../../../domain/entities/contact_model.dart';
import '../../../services/p2p_service.dart';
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
    final String payload = code.substring('NISBAT:'.length);
    final List<String> parts = payload.split('|');
    if (parts.length != 3) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Update both phones and open a new pairing QR.')));
      }
      return;
    }

    final String scannedPeerId = parts[0].trim();
    final String publicKeyBase64 = parts[1].trim();
    if (scannedPeerId.isEmpty || publicKeyBase64.isEmpty) {
      return;
    }

    final String? derivedPeerId =
        await _peerIdFromPublicKeyBase64(publicKeyBase64);
    if (derivedPeerId == null || derivedPeerId != scannedPeerId || _handled) {
      return;
    }
    final String peerId = derivedPeerId;
    _handled = true;
    await _controller?.pauseCamera();

    if (!mounted) {
      return;
    }

    final NavigatorState navigator = Navigator.of(context);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final HiveService hive = context.read<HiveService>();
    final P2PService p2p = context.read<P2PService>();
    try {
      await p2p.session!.join(p2p.myPeerId!, peerId, parts[2]);
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(const SnackBar(
          content:
              Text('Pairing failed. Check connectivity and refresh the QR.')));
      _handled = false;
      await _controller?.resumeCamera();
      return;
    }

    ContactModel? existing = hive.contactsBox.get(peerId);
    if (existing == null) {
      for (final item in hive.contactsBox.values.whereType<ContactModel>()) {
        if (item.publicKeyBase64.trim() == publicKeyBase64) {
          existing = item;
          break;
        }
      }
    }

    final ContactModel contact = existing ??
        ContactModel(
          peerId: peerId,
          publicKeyBase64: publicKeyBase64,
          nickname: 'Contact ${peerId.substring(0, 6)}',
          lastSeen: DateTime.now().millisecondsSinceEpoch,
        );

    final ContactModel canonicalContact = ContactModel(
      peerId: peerId,
      publicKeyBase64: publicKeyBase64,
      nickname: contact.nickname,
      lastSeen: DateTime.now().millisecondsSinceEpoch,
    );

    await hive.saveContact(canonicalContact);
    if (_normalizePeerId(contact.peerId) != _normalizePeerId(peerId)) {
      await hive.contactsBox.delete(contact.peerId);
    }

    if (!mounted) {
      return;
    }

    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
          content: Row(
            children: <Widget>[
              SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(width: 12),
              Expanded(child: Text('Connecting securely...')),
            ],
          ),
        ),
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 100));

    try {
      await p2p.connectToPeer(peerId, publicKeyBase64);
      if (!mounted) {
        return;
      }

      navigator.pop();
      navigator.pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(contact: canonicalContact),
        ),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      navigator.pop();

      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Connection failed'),
          content: Text(error.toString()),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Retry'),
            ),
          ],
        ),
      );

      messenger.showSnackBar(
        SnackBar(
          content: Text('Failed to connect: ${error.toString()}'),
          backgroundColor: colorScheme.errorContainer,
        ),
      );

      _handled = false;
      try {
        await _controller?.resumeCamera();
      } catch (_) {}
    }
  }

  Future<String?> _peerIdFromPublicKeyBase64(String publicKeyBase64) async {
    try {
      final List<int> bytes = base64Decode(publicKeyBase64);
      if (bytes.length != 32) return null;
      final List<int> digest = (await Sha256().hash(bytes)).bytes;
      final StringBuffer buffer = StringBuffer();
      for (final b in digest) {
        buffer.write(b.toRadixString(16).padLeft(2, '0'));
      }
      return buffer.toString();
    } catch (_) {
      return null;
    }
  }

  String _normalizePeerId(String value) => value.trim().toLowerCase();
}
