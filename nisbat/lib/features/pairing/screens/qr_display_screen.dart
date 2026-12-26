// lib/features/pairing/screens/qr_display_screen.dart

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../services/p2p_service.dart';
import '../../../services/peer_session.dart';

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
  late final P2PService _service;
  late Future<String> _payload;
  Timer? _expiry;
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    _service = context.read<P2PService>();
    _payload = _createPayload();
  }

  Future<String> _createPayload() async {
    final String code;
    try {
      code = await _service.createPairingCode();
    } catch (_) {
      if (mounted && !_service.signedIn) {
        _service.addListener(_onSignIn);
      }
      rethrow;
    }
    if (mounted) {
      _expiry = Timer(const Duration(minutes: 5), () {
        setState(() => _expired = true);
      });
    }
    return code;
  }

  void _onSignIn() {
    if (_service.signedIn) _refresh();
  }

  void _refresh() {
    _service.removeListener(_onSignIn);
    _expiry?.cancel();
    setState(() {
      _expired = false;
      _payload = _createPayload();
    });
  }

  @override
  void dispose() {
    _service.removeListener(_onSignIn);
    _expiry?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final name = _service.myDisplayName;
    final accepted =
        context.select<P2PService, String?>((s) => s.acceptedInvite);

    final code = FutureBuilder<String>(
      future: _payload,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (accepted != null && snapshot.data?.endsWith('|$accepted') == true) {
          return Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('Paired. Open Chats to start messaging.'),
              TextButton(
                  onPressed: _refresh, child: const Text('Create another QR')),
            ]),
          );
        }
        if (snapshot.hasError || _expired) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                      _expired
                          ? 'This QR code has expired.'
                          : pairingError(snapshot.error),
                      textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                    label: Text(_expired ? 'Refresh QR' : 'Retry'),
                  ),
                ],
              ),
            ),
          );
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
                      data: snapshot.requireData,
                      size: 240,
                      backgroundColor: Colors.white,
                      padding: const EdgeInsets.all(20),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextButton(
                    onPressed: _refresh,
                    child: const Text(
                        'Single use · valid for 5 minutes · Refresh')),
              ],
            ),
          ),
        );
      },
    );
    return Column(children: [
      if (name != null)
        Text(name, style: Theme.of(context).textTheme.headlineSmall),
      code,
    ]);
  }
}
