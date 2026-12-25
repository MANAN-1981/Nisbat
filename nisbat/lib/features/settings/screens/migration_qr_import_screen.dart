import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:provider/provider.dart';

import '../../../services/camera_session_guard.dart';
import '../../../services/migration_service.dart';

class MigrationQrImportScreen extends StatefulWidget {
  const MigrationQrImportScreen({super.key});

  @override
  State<MigrationQrImportScreen> createState() =>
      _MigrationQrImportScreenState();
}

class _MigrationQrImportScreenState extends State<MigrationQrImportScreen>
    with WidgetsBindingObserver {
  static const MethodChannel _windowSecurityChannel =
      MethodChannel('nisbat/window_security');

  late final MobileScannerController _controller;

  bool _handled = false;
  bool _isDisposed = false;
  bool _isClosing = false;
  bool _cameraRunning = false;
  bool _cameraStarting = false;
  bool _cameraStopping = false;
  bool _sessionAcquired = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _controller = MobileScannerController(
      detectionSpeed: DetectionSpeed.noDuplicates,
      facing: CameraFacing.back,
      torchEnabled: false,
      autoStart: false,
      formats: <BarcodeFormat>[BarcodeFormat.qrCode],
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_safeStartCamera(delay: const Duration(milliseconds: 450)));
    });
  }

  @override
  void dispose() {
    _isDisposed = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_safeStopCamera());
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isDisposed) {
      return;
    }

    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_safeStopCamera());
      return;
    }

    if (state == AppLifecycleState.resumed) {
      unawaited(_safeStartCamera(delay: const Duration(milliseconds: 450)));
    }
  }

  Future<void> _safeStartCamera({Duration delay = Duration.zero}) async {
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }

    if (_isDisposed || !mounted || _isClosing) {
      return;
    }
    if (_cameraRunning || _cameraStarting) {
      return;
    }
    if (_cameraStopping) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }

    _cameraStarting = true;
    try {
      if (!_sessionAcquired) {
        await CameraSessionGuard.acquire();
        _sessionAcquired = true;
      }
      await _clearSecureFlagForScanner();
      await Future<void>.delayed(const Duration(milliseconds: 180));
      await _controller.start();
      _cameraRunning = true;
    } catch (_) {
      _cameraRunning = false;
      if (_sessionAcquired) {
        CameraSessionGuard.release();
        _sessionAcquired = false;
      }
    } finally {
      _cameraStarting = false;
    }
  }

  Future<void> _clearSecureFlagForScanner() async {
    try {
      await _windowSecurityChannel.invokeMethod<void>('disableSecure');
    } catch (_) {
      // Best-effort: scanner can still proceed.
    }
  }

  Future<void> _safeStopCamera() async {
    if (_cameraStopping || (!_cameraRunning && !_cameraStarting)) {
      return;
    }

    _cameraStopping = true;
    try {
      await _controller.stop();
    } catch (_) {
      // Ignore stop-time races during route transitions.
    } finally {
      _cameraRunning = false;
      _cameraStarting = false;
      _cameraStopping = false;
      if (_sessionAcquired) {
        CameraSessionGuard.release();
        _sessionAcquired = false;
      }
    }
  }

  Future<void> _closeScanner() async {
    if (_isClosing) {
      return;
    }
    _isClosing = true;
    await _safeStopCamera();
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
          title: const Text('Scan Export QR'),
          backgroundColor: colorScheme.surface,
          foregroundColor: colorScheme.onSurface,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _closeScanner,
          ),
        ),
        body: Stack(
          children: <Widget>[
            MobileScanner(
              controller: _controller,
              errorBuilder: (context, error) => _buildCameraError(error),
              onDetect: (capture) async {
                if (_handled || _isDisposed || _isClosing) {
                  return;
                }

                final String? code = capture.barcodes.firstOrNull?.rawValue;
                if (code == null ||
                    !code.startsWith(MigrationService.qrPrefix)) {
                  return;
                }

                _handled = true;
                await _safeStopCamera();
                await _startImport(code);
              },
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
                        'Scan the old device export QR to start migration',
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

  Widget _buildCameraError(MobileScannerException error) {
    String message;
    switch (error.errorCode) {
      case MobileScannerErrorCode.controllerUninitialized:
        message = 'Camera is starting up…';
        break;
      case MobileScannerErrorCode.permissionDenied:
        message = 'Camera permission denied. Please enable it in Settings.';
        break;
      default:
        message = 'Camera unavailable. Please try again.';
        break;
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.camera_alt_outlined, size: 48),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: () async {
                await _safeStartCamera();
              },
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _startImport(String qrData) async {
    final MigrationService migration = context.read<MigrationService>();
    final NavigatorState navigator = Navigator.of(context);
    final proceed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Switch to the old phone’s chats?'),
        content: const Text(
            'After restart, this phone will use the imported identity and history. Chats already on this phone will stay separate. Only scan your own old phone.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Import')),
        ],
      ),
    );
    if (!mounted) return;
    if (proceed != true) {
      _handled = false;
      await _safeStartCamera();
      return;
    }

    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          title: const Text('Migrating data...'),
          content: SizedBox(
            width: 320,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                StreamBuilder<String>(
                  stream: migration.statusStream,
                  initialData: 'Starting...',
                  builder: (context, snapshot) =>
                      Text(snapshot.data ?? 'Starting...'),
                ),
                const SizedBox(height: 12),
                StreamBuilder<int>(
                  stream: migration.progressStream,
                  initialData: 0,
                  builder: (context, snapshot) {
                    final int progress = (snapshot.data ?? 0).clamp(0, 100);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        LinearProgressIndicator(value: progress / 100),
                        const SizedBox(height: 8),
                        Text('$progress%'),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 100));

    try {
      await migration.importFromQrCode(qrData);
      if (!mounted) {
        return;
      }
      navigator.pop();
      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Migration complete'),
          content: Text(
            'Close and reopen Nisbat on this phone to load your transferred chats.'
            '${migration.missingAttachments > 0 ? " Attachments missing on the old phone: ${migration.missingAttachments}." : ""}',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      if (!mounted) {
        return;
      }
      await _closeScanner();
    } catch (error) {
      if (!mounted) {
        return;
      }
      navigator.pop();
      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Migration failed'),
          content: Text(error.toString()),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Retry'),
            ),
          ],
        ),
      );
      _handled = false;
      await _safeStartCamera(delay: const Duration(milliseconds: 450));
    }
  }
}
