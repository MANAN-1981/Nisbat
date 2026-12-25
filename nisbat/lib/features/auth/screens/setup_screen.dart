import 'package:flutter/material.dart';

class SetupScreen extends StatelessWidget {
  const SetupScreen({super.key, required this.onGenerateIdentity});

  final Future<void> Function() onGenerateIdentity;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Welcome'),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
      ),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('Welcome to Nisbat', style: textTheme.titleLarge),
                  const SizedBox(height: 12),
                  Text(
                    'Generate your local identity to start encrypted, serverless chat.',
                    style: textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: () async {
                      await onGenerateIdentity();
                    },
                    icon: const Icon(Icons.verified_user),
                    label: const Text('Generate My Identity'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
