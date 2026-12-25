import 'dart:io';

import 'package:permission_handler/permission_handler.dart';

class PermissionHelper {
  const PermissionHelper._();

  static Future<bool> requestMigrationPermissions() async {
    try {
      final statuses = <PermissionStatus>[];
      statuses.add(await Permission.location.request());

      if (Platform.isAndroid) {
        statuses.add(await Permission.manageExternalStorage.request());
        try {
          statuses.add(await Permission.nearbyWifiDevices.request());
        } catch (_) {
          // nearbyWifiDevices is not available on all Android versions/devices.
        }
      }

      return statuses.every((status) => status.isGranted || status.isLimited);
    } catch (_) {
      return false;
    }
  }
}
