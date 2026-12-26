import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';

import 'secure_storage_service.dart';

enum AuthResult { success, failure, lockedOut, cancelled, notEnrolled }

class LockService {
  LockService._() : _now = DateTime.now;

  @visibleForTesting
  LockService.forTesting(this._now);

  final DateTime Function() _now;
  bool _checking = false;

  static final LockService instance = LockService._();

  final LocalAuthentication _localAuth = LocalAuthentication();

  bool _isLocked = true;
  bool _biometricAvailable = false;
  int _failedBiometricAttempts = 0;
  int _failedPasscodeAttempts = 0;
  bool _showingPasscodeFallback = false;
  DateTime? _lockedUntil;
  bool _biometricInProgress = false;

  final ValueNotifier<bool> isLockedNotifier = ValueNotifier<bool>(true);

  bool get isLocked => _isLocked;
  bool get biometricAvailable => _biometricAvailable;
  bool get shouldUseBiometric =>
      _biometricAvailable && !_showingPasscodeFallback;
  bool get isPasscodeFallbackEnabled => _showingPasscodeFallback;

  Future<void> initialize() async {
    try {
      await _restoreRetries();
    } catch (_) {
      // Keep device authentication available. Passcode entry retries the read.
      _lockedUntil = _now().add(const Duration(seconds: 30));
    }
    await _cacheBiometricAvailability();
  }

  Future<void> _restoreRetries() async {
    final state = await SecureStorageService.instance.readRetries();
    _failedPasscodeAttempts = state.$1;
    _lockedUntil = state.$2;
    final limit = _now().add(const Duration(seconds: 30));
    if (_lockedUntil?.isAfter(limit) == true) {
      await SecureStorageService.instance.writeRetries(0, limit);
      _lockedUntil = limit;
    }
  }

  Future<void> _cacheBiometricAvailability() async {
    try {
      final bool supported = await _localAuth.isDeviceSupported();
      final bool canCheck = await _localAuth.canCheckBiometrics;
      if (!supported || !canCheck) {
        _biometricAvailable = false;
        return;
      }
      final List<BiometricType> available =
          await _localAuth.getAvailableBiometrics();
      _biometricAvailable = available.isNotEmpty;
    } catch (_) {
      _biometricAvailable = false;
    }
  }

  Future<void> refreshBiometricAvailability() async {
    await _cacheBiometricAvailability();
  }

  Duration get lockoutRemaining {
    final until = _lockedUntil;
    if (until == null) {
      return Duration.zero;
    }
    final remaining = until.difference(_now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void lock() {
    if (_isLocked) {
      return;
    }
    _isLocked = true;
    isLockedNotifier.value = true;
  }

  Future<void> createPasscode(String passcode) async {
    await SecureStorageService.instance.savePasscode(passcode);
    await _unlock(afterSetup: true);
  }

  Future<void> _unlock({bool afterSetup = false}) async {
    await SecureStorageService.instance.writeRetries(0, null);
    if (!_isLocked) {
      return;
    }
    _isLocked = false;
    _failedBiometricAttempts = 0;
    _failedPasscodeAttempts = 0;
    _lockedUntil = null;
    _showingPasscodeFallback = false;
    if (afterSetup) {
      isLockedNotifier.value = false;
      return;
    }
    Future<void>.delayed(const Duration(milliseconds: 350), () {
      if (!_isLocked) {
        isLockedNotifier.value = false;
      }
    });
  }

  void usePasscodeFallback() {
    _showingPasscodeFallback = true;
  }

  Future<AuthResult> authenticateWithBiometric() async {
    if (!_isLocked) {
      return AuthResult.success;
    }

    if (!shouldUseBiometric) {
      return AuthResult.notEnrolled;
    }

    if (_biometricInProgress || _checking) {
      return AuthResult.cancelled;
    }

    _biometricInProgress = true;

    try {
      final bool success = await _localAuth.authenticate(
        localizedReason: 'Place your finger on the sensor to unlock',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
          useErrorDialogs: true,
          sensitiveTransaction: true,
        ),
      );

      if (success) {
        await _unlock();
        _failedBiometricAttempts = 0;
        return AuthResult.success;
      }

      _failedBiometricAttempts += 1;
      if (_failedBiometricAttempts >= 3) {
        _showingPasscodeFallback = true;
      }
      return AuthResult.failure;
    } on PlatformException catch (error) {
      final code = error.code.toLowerCase();
      if (code.contains('notavailable') || code.contains('notenrolled')) {
        _biometricAvailable = false;
        _showingPasscodeFallback = true;
        return AuthResult.notEnrolled;
      }
      if (code.contains('lockedout') || code.contains('permanentlylockedout')) {
        _showingPasscodeFallback = true;
        return AuthResult.lockedOut;
      }
      if (code.contains('notrecognized')) {
        _failedBiometricAttempts += 1;
        if (_failedBiometricAttempts >= 3) {
          _showingPasscodeFallback = true;
        }
        return AuthResult.failure;
      }
      return AuthResult.cancelled;
    } catch (_) {
      _failedBiometricAttempts += 1;
      if (_failedBiometricAttempts >= 3) {
        _showingPasscodeFallback = true;
      }
      return AuthResult.failure;
    } finally {
      _biometricInProgress = false;
    }
  }

  Future<AuthResult> authenticateWithPasscode(String input) async {
    if (_checking || _biometricInProgress) return AuthResult.cancelled;
    _checking = true;
    try {
      await _restoreRetries();
      if (lockoutRemaining > Duration.zero) return AuthResult.lockedOut;
      final storage = SecureStorageService.instance;
      final last = ++_failedPasscodeAttempts >= 5;
      _lockedUntil = last ? _now().add(const Duration(seconds: 30)) : null;
      // Reserve this attempt before checking so an interrupted check still counts.
      await storage.writeRetries(
          last ? 0 : _failedPasscodeAttempts, _lockedUntil);
      if (await storage.verifyPasscode(input)) {
        await _unlock();
        return AuthResult.success;
      }
      return last ? AuthResult.lockedOut : AuthResult.failure;
    } catch (_) {
      _lockedUntil = _now().add(const Duration(seconds: 30));
      return AuthResult.lockedOut;
    } finally {
      _checking = false;
    }
  }

  void resetFallback() {
    _showingPasscodeFallback = false;
    _failedBiometricAttempts = 0;
  }
}
