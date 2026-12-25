// lib/features/pairing/screens/qr_display_screen.dart

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:cryptography/cryptography.dart';

import '../../../crypto/identity_manager.dart';
import '../../../services/p2p_service.dart';

class QRDisplayScreen extends StatelessWidget {
  const QRDisplayScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('My QR')),
        body: const SingleChildScrollView(child: PairingCode()),
      );
}

class PairingCode extends StatefulWidget {
  const PairingCode({super.key});
  @override
  State<PairingCode> createState() => _PairingCodeState();
}

class _PairingCodeState extends State<PairingCode> {
  late Future<_QrPayload> _payload = _createPayload(context);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return FutureBuilder<_QrPayload>(
      future: _payload,
      builder: (context, snapshot) {
        final payload = snapshot.data;
        if (snapshot.hasError) {
          return Center(
              child: TextButton(
                  onPressed: () =>
                      setState(() => _payload = _createPayload(context)),
                  child: const Text('Pairing unavailable. Tap to retry.')));
        }
        if (payload == null ||
            snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }

        return Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: QrImageView(
                      data: payload.data,
                      size: 240,
                      eyeStyle: QrEyeStyle(
                          eyeShape: QrEyeShape.square,
                          color: colorScheme.primary),
                      dataModuleStyle: QrDataModuleStyle(
                        dataModuleShape: QrDataModuleShape.square,
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText(payload.peerId, style: textTheme.bodySmall),
                TextButton(
                    onPressed: () =>
                        setState(() => _payload = _createPayload(context)),
                    child: const Text(
                        'Single use · valid for 5 minutes · Refresh')),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<_QrPayload> _createPayload(BuildContext context) async {
    final service = context.read<P2PService>();
    final peerId = service.myPeerId!;
    final invite = await service.session!.invite(peerId);
    final identity = await IdentityManager.instance.getOrCreateIdentity();
    final publicKey = await identity.extractPublicKey();
    final simplePublicKey = publicKey as SimplePublicKey;
    final publicKeyBase64 =
        IdentityManager.instance.publicKeyToBase64(simplePublicKey);

    return _QrPayload(
      peerId: peerId,
      data: 'NISBAT:$peerId|$publicKeyBase64|$invite',
    );
  }
}

class _QrPayload {
  const _QrPayload({required this.peerId, required this.data});

  final String peerId;
  final String data;
}
