import 'dart:async';

import 'package:flutter/material.dart';

import 'lock_screen.dart';
import 'lock_service.dart';
import 'passcode_setup_screen.dart';
import 'secure_storage_service.dart';

class LockGate extends StatefulWidget {
  const LockGate({super.key, required this.child});

  final Widget child;

  @override
  State<LockGate> createState() => _LockGateState();
}

class _LockGateState extends State<LockGate> with WidgetsBindingObserver {
  bool _bootstrapped = false;
  Timer? _backgroundLockTimer;
  Route<void>? _lockRoute;
  static const Duration _backgroundLockDelay = Duration(milliseconds: 1200);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bootstrap();
    });
  }

  Future<void> _bootstrap() async {
    await LockService.instance.initialize();

    final hasPasscode = await SecureStorageService.instance.isPasscodeSet();
    if (!mounted) {
      return;
    }

    if (hasPasscode) {
      LockService.instance.lock();
    } else {
      final created = await Navigator.of(context).push(
        MaterialPageRoute<bool>(
          builder: (_) => const PasscodeSetupScreen(),
          fullscreenDialog: true,
        ),
      );
      if (created != true) return;
    }

    if (!mounted) {
      return;
    }

    setState(() {
      _bootstrapped = true;
    });
  }

  @override
  void dispose() {
    _backgroundLockTimer?.cancel();
    LockService.instance.isLockedNotifier.removeListener(_dismissLockRoute);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _scheduleBackgroundLock();
      return;
    }

    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive) {
      // Opening notification/quick settings shade can trigger `inactive`.
      // Keep the app unlocked in that case while user is still in-app.
      _cancelPendingBackgroundLock();
    }
  }

  void _scheduleBackgroundLock() {
    _cancelPendingBackgroundLock();
    _backgroundLockTimer = Timer(_backgroundLockDelay, () {
      if (!mounted || !_bootstrapped || LockService.instance.isLocked) return;
      // A pushed chat covers this gate. Put the unlock screen above that
      // route so the chat stays inactive until the user can see it again.
      if (ModalRoute.of(context)?.isCurrent == false) {
        final route =
            MaterialPageRoute<void>(builder: (_) => const LockScreen());
        _lockRoute = route;
        LockService.instance.isLockedNotifier.addListener(_dismissLockRoute);
        unawaited(Navigator.of(context).push(route));
      }
      LockService.instance.lock();
    });
  }

  void _dismissLockRoute() {
    if (LockService.instance.isLockedNotifier.value) return;
    LockService.instance.isLockedNotifier.removeListener(_dismissLockRoute);
    final route = _lockRoute;
    _lockRoute = null;
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  void _cancelPendingBackgroundLock() {
    _backgroundLockTimer?.cancel();
    _backgroundLockTimer = null;
  }

  @override
  Widget build(BuildContext context) {
    if (!_bootstrapped) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    return ValueListenableBuilder<bool>(
      valueListenable: LockService.instance.isLockedNotifier,
      builder: (context, isLocked, child) {
        if (isLocked && _lockRoute == null) {
          return const LockScreen();
        }
        return child!;
      },
      child: widget.child,
    );
  }
}
