import 'package:flutter/material.dart';

import '../../../core/utils/display_name.dart';

class DisplayNameScreen extends StatefulWidget {
  const DisplayNameScreen({super.key, required this.onSave});

  final Future<void> Function(String name) onSave;

  @override
  State<DisplayNameScreen> createState() => _DisplayNameScreenState();
}

class _DisplayNameScreenState extends State<DisplayNameScreen> {
  String? _input;
  String? _saveError;
  bool _saving = false;

  Future<void> _submit() async {
    final name = displayNameFrom(_input);
    if (_saving || name == null) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      await widget.onSave(name);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = 'Could not save your name. Please try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = validateDisplayName(_input);
    final canContinue = !_saving && error == null;
    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: const Text('Choose a display name'),
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Your contacts will see this name in chats.',
                        style: Theme.of(context).textTheme.bodyLarge),
                    const SizedBox(height: 20),
                    TextField(
                      autofocus: true,
                      enabled: !_saving,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        labelText: 'Display name',
                        helperText: 'Up to $displayNameLimit characters',
                        errorText: _input == null ? null : error ?? _saveError,
                        errorMaxLines: 3,
                      ),
                      onChanged: (value) => setState(() {
                        _input = value;
                        _saveError = null;
                      }),
                      onSubmitted: (_) => _submit(),
                    ),
                    const SizedBox(height: 20),
                    FilledButton(
                      onPressed: canContinue ? _submit : null,
                      child: Text(_saving ? 'Saving…' : 'Continue'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
