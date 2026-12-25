import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../services/migration_service.dart';
import '../../../services/scanner_launch_service.dart';
import 'migration_qr_export_screen.dart';
import 'migration_qr_import_screen.dart';

class MigrationScreen extends StatelessWidget {
  const MigrationScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
  final migration = context.read<MigrationService>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Device Migration'),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            FilledButton.icon(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const MigrationQrExportScreen()),
                );
              },
              icon: const Icon(Icons.qr_code_2),
              label: const Text('Show export QR (old phone)'),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: () async {
                await ScannerLaunchService.prepareForScannerLaunch();
                if (!context.mounted) {
                  return;
                }
                Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const MigrationQrImportScreen()),
                );
              },
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Scan old phone export QR'),
            ),
            const SizedBox(height: 24),
            StreamBuilder<int>(
              stream: migration.progressStream,
              initialData: 0,
              builder: (context, snapshot) {
                final progress = snapshot.data ?? 0;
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
