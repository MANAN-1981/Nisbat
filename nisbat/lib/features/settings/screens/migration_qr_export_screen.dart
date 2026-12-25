import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../services/migration_service.dart';

class MigrationQrExportScreen extends StatefulWidget {
  const MigrationQrExportScreen({super.key});

  @override
  State<MigrationQrExportScreen> createState() =>
      _MigrationQrExportScreenState();
}

class _MigrationQrExportScreenState extends State<MigrationQrExportScreen> {
  MigrationQrOffer? _offer;
  String? _qrData;
  String? _error;
  bool _started = false;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;
  bool _isRegenerating = false;

  bool get _isExpired => _offer != null && _remaining <= Duration.zero;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) {
      return;
    }
    _started = true;
    _startSession();
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    unawaited(MigrationService.instance.stopWaiting());
    super.dispose();
  }

  Future<void> _startSession({bool regenerate = false}) async {
    final migration = context.read<MigrationService>();
    if (regenerate && mounted) {
      setState(() {
        _isRegenerating = true;
      });
    }

    try {
      final offer = await migration.startQrExportSession();
      final qr = migration.buildQrData(offer);
      if (!mounted) {
        await migration.stopWaiting();
        return;
      }
      setState(() {
        _offer = offer;
        _qrData = qr;
        _error = null;
        _isRegenerating = false;
      });
      _startCountdown(offer.expiresAt);
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.toString();
        _isRegenerating = false;
      });
    }
  }

  void _startCountdown(DateTime expiresAt) {
    _countdownTimer?.cancel();
    _tickCountdown(expiresAt);
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      _tickCountdown(expiresAt);
      if (_remaining <= Duration.zero) {
        timer.cancel();
      }
    });
  }

  void _tickCountdown(DateTime expiresAt) {
    final now = DateTime.now();
    final remaining = expiresAt.difference(now);
    final safeRemaining = remaining.isNegative ? Duration.zero : remaining;
    if (!mounted) {
      return;
    }
    setState(() {
      _remaining = safeRemaining;
    });
  }

  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds;
    final minutes = (totalSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final migration = context.read<MigrationService>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Export Migration QR'),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (_error != null)
              Card(
                color: colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(_error!, style: textTheme.bodyMedium),
                ),
              )
            else if (_qrData == null)
              const Center(child: CircularProgressIndicator())
            else ...<Widget>[
              Center(
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Stack(
                      alignment: Alignment.center,
                      children: <Widget>[
                        Opacity(
                          opacity: _isExpired ? 0.35 : 1,
                          child: QrImageView(
                            data: _qrData!,
                            size: 240,
                          ),
                        ),
                        if (_isExpired)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: colorScheme.errorContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              'QR expired',
                              style: textTheme.labelMedium,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text('1) Keep this screen open on old device',
                  style: textTheme.bodyMedium),
              Text('2) On new device scan this QR',
                  style: textTheme.bodyMedium),
              Text('3) Transfer starts automatically',
                  style: textTheme.bodyMedium),
              const SizedBox(height: 8),
              if (_offer != null)
                Text(
                  'Host: ${_offer!.host}:${_offer!.port}  •  Expires: ${_offer!.expiresAt.toLocal()}',
                  style: textTheme.bodySmall,
                ),
              const SizedBox(height: 6),
              Text(
                'Expires in ${_formatDuration(_remaining)}',
                style: textTheme.bodyMedium?.copyWith(
                  color: _isExpired ? colorScheme.error : colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (_isExpired) ...<Widget>[
                const SizedBox(height: 8),
                FilledButton.tonalIcon(
                  onPressed: _isRegenerating
                      ? null
                      : () => _startSession(regenerate: true),
                  icon: _isRegenerating
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: Text(
                      _isRegenerating ? 'Regenerating...' : 'Regenerate QR'),
                ),
              ],
            ],
            const SizedBox(height: 20),
            StreamBuilder<String>(
              stream: migration.statusStream,
              initialData: 'Waiting...',
              builder: (context, snapshot) {
                return Text(snapshot.data ?? 'Waiting...',
                    style: textTheme.bodyMedium);
              },
            ),
            const SizedBox(height: 8),
            StreamBuilder<int>(
              stream: migration.progressStream,
              initialData: 0,
              builder: (context, snapshot) {
                final progress = (snapshot.data ?? 0).clamp(0, 100);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    LinearProgressIndicator(
                      value: progress / 100,
                      color: colorScheme.primary,
                      backgroundColor: colorScheme.surfaceContainerHighest,
                    ),
                    const SizedBox(height: 8),
                    Text('$progress%', style: textTheme.bodySmall),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
