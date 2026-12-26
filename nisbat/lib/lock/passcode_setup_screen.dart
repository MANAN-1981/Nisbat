import 'package:flutter/material.dart';

import 'lock_service.dart';
import 'secure_storage_service.dart';

class PasscodeSetupScreen extends StatefulWidget {
  const PasscodeSetupScreen({super.key});

  @override
  State<PasscodeSetupScreen> createState() => _PasscodeSetupScreenState();
}

class _PasscodeSetupScreenState extends State<PasscodeSetupScreen> {
  final List<String> _currentInput = <String>[];
  String? _firstPasscodeHash;
  bool _confirmStage = false;
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: const Text('Create Your Passcode'),
        ),
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: <Widget>[
                const SizedBox(height: 24),
                Text(
                  _confirmStage ? 'Confirm your 6-digit passcode' : 'Enter a 6-digit passcode',
                  style: textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                _PasscodeDots(length: _currentInput.length),
                const SizedBox(height: 28),
                Expanded(child: _buildNumpad()),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNumpad() {
    final keys = <_PadKey>[
      ...List<_PadKey>.generate(9, (i) => _PadKey.label('${i + 1}')),
      const _PadKey.backspace(),
      const _PadKey.label('0'),
      const _PadKey.submit(),
    ];

    return GridView.builder(
      physics: const NeverScrollableScrollPhysics(),
      itemCount: keys.length,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: 1.25,
      ),
      itemBuilder: (context, index) {
        final key = keys[index];
        return ElevatedButton(
          onPressed: () => _onKeyTap(key),
          child: key.icon != null ? Icon(key.icon) : Text(key.value ?? ''),
        );
      },
    );
  }

  Future<void> _onKeyTap(_PadKey key) async {
    if (_saving) return;
    if (key.isBackspace) {
      if (_currentInput.isEmpty) {
        return;
      }
      setState(() {
        _currentInput.removeLast();
      });
      return;
    }

    if (key.isSubmit) {
      if (_currentInput.length != 6) {
        return;
      }
      await _submit();
      return;
    }

    final digit = key.value;
    if (digit == null || _currentInput.length >= 6) {
      return;
    }
    setState(() {
      _currentInput.add(digit);
    });
  }

  Future<void> _submit() async {
    final raw = _currentInput.join();
    final currentHash = SecureStorageService.instance.hashForCompareOnly(raw);

    if (!_confirmStage) {
      setState(() {
        _firstPasscodeHash = currentHash;
        _confirmStage = true;
        _currentInput.clear();
      });
      return;
    }

    if (_firstPasscodeHash == currentHash) {
      _saving = true;
      try {
        await LockService.instance.createPasscode(raw);
      } catch (_) {
        _saving = false;
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save your passcode. Try again.'),
        ));
        return;
      }
      if (mounted) Navigator.of(context).pop(true);
      return;
    }

    if (!mounted) {
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Passcodes do not match. Try again.')),
    );

    setState(() {
      _firstPasscodeHash = null;
      _confirmStage = false;
      _currentInput.clear();
    });
  }
}

class _PasscodeDots extends StatelessWidget {
  const _PasscodeDots({required this.length});

  final int length;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List<Widget>.generate(6, (index) {
        final filled = index < length;
        return Container(
          width: 14,
          height: 14,
          margin: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: filled ? colorScheme.primary : colorScheme.outlineVariant,
          ),
        );
      }),
    );
  }
}

class _PadKey {
  const _PadKey._({this.value, this.icon, this.isBackspace = false, this.isSubmit = false});

  const _PadKey.label(String value) : this._(value: value);
  const _PadKey.backspace() : this._(icon: Icons.backspace_outlined, isBackspace: true);
  const _PadKey.submit() : this._(icon: Icons.check, isSubmit: true);

  final String? value;
  final IconData? icon;
  final bool isBackspace;
  final bool isSubmit;
}
