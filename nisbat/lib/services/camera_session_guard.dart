import 'dart:async';

class CameraSessionGuard {
  CameraSessionGuard._();

  static bool _inUse = false;
  static DateTime _lastReleaseAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Completer<void>? _releaseCompleter;

  static Future<void> acquire({
    Duration minReleaseCooldown = const Duration(milliseconds: 700),
  }) async {
    while (_inUse) {
      final Completer<void>? waiter = _releaseCompleter;
      if (waiter != null) {
        await waiter.future;
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    _inUse = true;
    _releaseCompleter = Completer<void>();

    final Duration elapsed = DateTime.now().difference(_lastReleaseAt);
    if (elapsed < minReleaseCooldown) {
      await Future<void>.delayed(minReleaseCooldown - elapsed);
    }
  }

  static void release() {
    if (!_inUse) {
      return;
    }

    _inUse = false;
    _lastReleaseAt = DateTime.now();
    final Completer<void>? waiter = _releaseCompleter;
    _releaseCompleter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }
}
