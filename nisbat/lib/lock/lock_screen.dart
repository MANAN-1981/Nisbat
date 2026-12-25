import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'lock_service.dart';

class LockScreen extends StatefulWidget {
  const LockScreen({super.key});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const MethodChannel _windowSecurityChannel =
      MethodChannel('nisbat/window_security');

  final List<String> _passcodeInput = <String>[];
  Timer? _lockoutTimer;
  Duration _lockoutRemaining = Duration.zero;
  String? _errorText;

  bool _biometricScanning = false;
  DateTime? _lastBiometricAttempt;

  late final AnimationController _shakeController;
  late final Animation<double> _shakeAnimation;

  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;

  @override
  void initState() {
    super.initState();

    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _shakeAnimation = TweenSequence<double>(<TweenSequenceItem<double>>[
      TweenSequenceItem(tween: Tween<double>(begin: 0, end: -10), weight: 1),
      TweenSequenceItem(tween: Tween<double>(begin: -10, end: 10), weight: 2),
      TweenSequenceItem(tween: Tween<double>(begin: 10, end: -8), weight: 2),
      TweenSequenceItem(tween: Tween<double>(begin: -8, end: 8), weight: 2),
      TweenSequenceItem(tween: Tween<double>(begin: 8, end: 0), weight: 1),
    ]).animate(CurvedAnimation(parent: _shakeController, curve: Curves.easeInOut));

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);
    _pulseAnimation = Tween<double>(begin: 1.0, end: 1.12).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    _enableSecureFlag();
    WidgetsBinding.instance.addObserver(this);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshLockout();
      _scheduleBiometricAttempt();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lockoutTimer?.cancel();
    _shakeController.dispose();
    _pulseController.dispose();
    _disableSecureFlag();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleBiometricAttempt();
    }
  }

  void _scheduleBiometricAttempt() {
    Future<void>.delayed(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      _tryBiometricIfApplicable();
    });
  }

  Future<void> _tryBiometricIfApplicable() async {
    final LockService lockService = LockService.instance;

    if (!lockService.isLocked) return;

    final DateTime now = DateTime.now();
    final DateTime? last = _lastBiometricAttempt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 1500)) {
      return;
    }

    if (!lockService.shouldUseBiometric) {
      if (mounted) setState(() {});
      return;
    }

    _lastBiometricAttempt = now;

    if (mounted) setState(() => _biometricScanning = true);

    final AuthResult result = await lockService.authenticateWithBiometric();

    if (!mounted) return;
    setState(() => _biometricScanning = false);

    switch (result) {
      case AuthResult.success:
        break;
      case AuthResult.failure:
        setState(() {
          _errorText = 'Fingerprint not recognized. Try again.';
        });
        break;
      case AuthResult.notEnrolled:
        setState(() {
          _errorText = 'No biometric enrolled. Use passcode instead.';
        });
        break;
      case AuthResult.lockedOut:
        setState(() {
          _errorText = 'Biometric locked. Use passcode.';
        });
        break;
      case AuthResult.cancelled:
        setState(() => _errorText = null);
        break;
    }
  }

  Future<void> _enableSecureFlag() async {
    if (!Platform.isAndroid) return;
    try {
      await _windowSecurityChannel.invokeMethod<void>('enableSecure');
    } catch (_) {}
  }

  Future<void> _disableSecureFlag() async {
    if (!Platform.isAndroid) return;
    try {
      await _windowSecurityChannel.invokeMethod<void>('disableSecure');
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final LockService lockService = LockService.instance;
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: colorScheme.surface,
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: <Color>[
                colorScheme.surface,
                colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
              ],
            ),
          ),
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      _buildHeader(colorScheme, textTheme),
                      const SizedBox(height: 40),
                      if (lockService.shouldUseBiometric)
                        _buildBiometricSection(lockService, colorScheme, textTheme)
                      else
                        _buildPasscodeSection(lockService, colorScheme, textTheme),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(ColorScheme colorScheme, TextTheme textTheme) {
    return Column(
      children: <Widget>[
        Container(
          width: 80,
          height: 80,
          decoration: BoxDecoration(
            color: colorScheme.primaryContainer,
            shape: BoxShape.circle,
          ),
          child: Icon(
            Icons.lock_rounded,
            size: 40,
            color: colorScheme.onPrimaryContainer,
          ),
        ),
        const SizedBox(height: 18),
        Text(
          'App Locked',
          style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
        Text(
          'Authenticate to continue',
          style:
              textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _buildBiometricSection(
    LockService lockService,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        GestureDetector(
          onTap: _biometricScanning ? null : _tryBiometricIfApplicable,
          child: AnimatedBuilder(
            animation: _pulseAnimation,
            builder: (BuildContext context, Widget? child) {
              return Transform.scale(
                scale: _biometricScanning ? _pulseAnimation.value : 1.0,
                child: child,
              );
            },
            child: Container(
              width: 120,
              height: 120,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colorScheme.primaryContainer.withValues(alpha: 0.5),
                border: Border.all(
                  color: _biometricScanning
                      ? colorScheme.primary
                      : colorScheme.outline.withValues(alpha: 0.4),
                  width: _biometricScanning ? 3 : 1.5,
                ),
                boxShadow: _biometricScanning
                    ? <BoxShadow>[
                        BoxShadow(
                          color: colorScheme.primary.withValues(alpha: 0.35),
                          blurRadius: 28,
                          spreadRadius: 6,
                        ),
                      ]
                    : null,
              ),
              child: Icon(
                Icons.fingerprint_rounded,
                size: 64,
                color: _biometricScanning
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 250),
          child: Text(
            _biometricScanning ? 'Scanning…' : 'Touch to Unlock',
            key: ValueKey<bool>(_biometricScanning),
            style: textTheme.titleMedium?.copyWith(
              color: _biometricScanning
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        if (_errorText != null) ...<Widget>[
          const SizedBox(height: 12),
          Text(
            _errorText!,
            style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 28),
        OutlinedButton(
          onPressed: () {
            lockService.usePasscodeFallback();
            setState(() => _errorText = null);
          },
          child: const Text('Use Passcode Instead'),
        ),
      ],
    );
  }

  Widget _buildPasscodeSection(
    LockService lockService,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final bool disabled = _lockoutRemaining > Duration.zero;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        AnimatedBuilder(
          animation: _shakeAnimation,
          builder: (BuildContext context, Widget? child) {
            return Transform.translate(
              offset: Offset(
                _shakeController.isAnimating ? _shakeAnimation.value : 0,
                0,
              ),
              child: child,
            );
          },
          child: _PasscodeDots(length: _passcodeInput.length),
        ),
        const SizedBox(height: 14),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 200),
          child: _errorText != null
              ? Text(
                  _errorText!,
                  key: ValueKey<String?>(_errorText),
                  style: textTheme.bodySmall?.copyWith(color: colorScheme.error),
                  textAlign: TextAlign.center,
                )
              : disabled
                  ? Text(
                      'Wait ${_lockoutRemaining.inSeconds}s before trying again',
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
                    )
                  : const SizedBox(height: 16),
        ),
        const SizedBox(height: 20),
        _buildNumpad(disabled, colorScheme, textTheme),
        if (lockService.biometricAvailable) ...<Widget>[
          const SizedBox(height: 16),
          TextButton.icon(
            onPressed: () {
              lockService.resetFallback();
              setState(() => _errorText = null);
              _tryBiometricIfApplicable();
            },
            icon: const Icon(Icons.fingerprint_rounded, size: 18),
            label: const Text('Use Biometric'),
          ),
        ],
      ],
    );
  }

  Widget _buildNumpad(bool disabled, ColorScheme colorScheme, TextTheme textTheme) {
    const List<List<String>> rows = <List<String>>[
      <String>['1', '2', '3'],
      <String>['4', '5', '6'],
      <String>['7', '8', '9'],
      <String>[' ' , '0', '⌫'],
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: rows.map((List<String> row) {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: row.map((String key) {
              return _buildKey(key, disabled, colorScheme, textTheme);
            }).toList(),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildKey(
    String key,
    bool disabled,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final bool isBackspace = key == '⌫';
    final bool isSubmit = key == '✓';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Material(
        color: isSubmit
            ? colorScheme.primary.withValues(alpha: 0.15)
            : colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: disabled ? null : () => _onKeyTap(key),
          splashColor: colorScheme.primary.withValues(alpha: 0.2),
          child: SizedBox(
            width: 76,
            height: 76,
            child: Center(
              child: isBackspace
                  ? Icon(
                      Icons.backspace_outlined,
                      size: 24,
                      color: disabled
                          ? colorScheme.onSurface.withValues(alpha: 0.3)
                          : colorScheme.onSurface,
                    )
                  : isSubmit
                      ? Icon(
                          Icons.check_rounded,
                          size: 28,
                          color: disabled
                              ? colorScheme.primary.withValues(alpha: 0.3)
                              : colorScheme.primary,
                        )
                      : Text(
                          key,
                          style: textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w500,
                            color: disabled
                                ? colorScheme.onSurface.withValues(alpha: 0.3)
                                : colorScheme.onSurface,
                          ),
                        ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _onKeyTap(String key) async {
    if (key == '⌫') {
      if (_passcodeInput.isEmpty) return;
      setState(() => _passcodeInput.removeLast());
      return;
    }
    if (key == '✓') {
      if (_passcodeInput.length == 6) await _submitPasscode();
      return;
    }
    if (_passcodeInput.length >= 6) return;
    setState(() {
      _passcodeInput.add(key);
      _errorText = null;
    });
    if (_passcodeInput.length == 6) await _submitPasscode();
  }

  Future<void> _submitPasscode() async {
    final String input = _passcodeInput.join();
    final AuthResult result = await LockService.instance.authenticateWithPasscode(input);
    if (!mounted) return;

    switch (result) {
      case AuthResult.success:
        setState(() {
          _passcodeInput.clear();
          _errorText = null;
        });
        break;
      case AuthResult.lockedOut:
        _refreshLockout();
        setState(() {
          _passcodeInput.clear();
          _errorText = 'Too many attempts. Please wait.';
        });
        break;
      case AuthResult.failure:
      case AuthResult.cancelled:
      case AuthResult.notEnrolled:
        _shakeController.forward(from: 0);
        setState(() {
          _passcodeInput.clear();
          _errorText = 'Incorrect passcode';
        });
        break;
    }
  }

  void _refreshLockout() {
    _lockoutTimer?.cancel();
    setState(() {
      _lockoutRemaining = LockService.instance.lockoutRemaining;
    });
    if (_lockoutRemaining <= Duration.zero) return;

    _lockoutTimer = Timer.periodic(const Duration(seconds: 1), (Timer timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final Duration remaining = LockService.instance.lockoutRemaining;
      setState(() {
        _lockoutRemaining = remaining;
        if (_lockoutRemaining <= Duration.zero) _errorText = null;
      });
      if (remaining <= Duration.zero) timer.cancel();
    });
  }
}

class _PasscodeDots extends StatelessWidget {
  const _PasscodeDots({required this.length});
  final int length;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List<Widget>.generate(6, (int index) {
        final bool filled = index < length;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          width: filled ? 16 : 14,
          height: filled ? 16 : 14,
          margin: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: filled ? colorScheme.primary : colorScheme.outlineVariant,
            boxShadow: filled
                ? <BoxShadow>[
                    BoxShadow(
                      color: colorScheme.primary.withValues(alpha: 0.4),
                      blurRadius: 6,
                      spreadRadius: 1,
                    ),
                  ]
                : null,
          ),
        );
      }),
    );
  }
}
