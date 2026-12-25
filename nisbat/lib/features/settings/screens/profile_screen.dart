import 'package:flutter/material.dart';
import '../../../data/local/hive_service.dart';
import '../../pairing/screens/qr_display_screen.dart';
import '../../../services/scanner_launch_service.dart';
import 'migration_qr_export_screen.dart';
import 'migration_qr_import_screen.dart';
import 'migration_screen.dart';

class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final hive = HiveService.instance;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const PairingCode(),
          if (hive.recoveryBox.isNotEmpty)
            Text(
                'Encrypted legacy archive: ${hive.recoveryBox.length} original records.'),
          if (hive.pendingMediaProtection != 0)
            Text(
                '${hive.pendingMediaProtection} attachments could not be protected. Check free space and restart Nisbat to retry.'),
          const SizedBox(height: 24),
          Text('Device migration', style: textTheme.titleSmall),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const MigrationQrExportScreen()),
              );
            },
            icon: const Icon(Icons.qr_code_2),
            label: const Text('Show export QR (old phone)'),
          ),
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
            onPressed: () async {
              await ScannerLaunchService.prepareForScannerLaunch();
              if (!context.mounted) {
                return;
              }
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const MigrationQrImportScreen()),
              );
            },
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan old phone export QR'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const MigrationScreen()),
              );
            },
            child: const Text('Open migration details'),
          ),
        ],
      ),
    );
  }
}
