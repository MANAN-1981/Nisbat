import 'dart:async';

import 'package:flutter/services.dart';

class ScannerLaunchService {
  ScannerLaunchService._();

  static const MethodChannel _windowSecurityChannel =
      MethodChannel('nisbat/window_security');

  static Future<void> prepareForScannerLaunch({
    Duration delay = const Duration(milliseconds: 450),
  }) async {
    try {
      await _windowSecurityChannel.invokeMethod<void>('disableSecure');
    } catch (_) {
      // Best-effort only.
    }

    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
  }
}
