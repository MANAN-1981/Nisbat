import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:path_provider/path_provider.dart';

import '../data/local/hive_service.dart';
import '../domain/entities/notification_payload.dart';

const _sparkLimit = 50;
final _peer = RegExp(r'^[0-9a-f]{64}$');
final _date = RegExp(r'^\d{4}-\d{2}-\d{2}$');
String _name(FileSystemEntity entry) =>
    entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
String notificationDay(DateTime date) =>
    date.toUtc().toIso8601String().substring(0, 10);

Future<void> _pruneOldDays(Directory root, String yesterday) async {
  await for (final entry in root.list(followLinks: false)) {
    final name = _name(entry);
    if (entry is Directory &&
        _date.hasMatch(name) &&
        name.compareTo(yesterday) < 0) {
      try {
        await entry.delete(recursive: true);
      } on PathNotFoundException {
        // A different profile already removed this day.
      }
    }
  }
}

Future<bool> reserveNotification(
  String? recipient,
  NotificationPayload payload, {
  RemoteMessage? push,
  Future<String?> Function()? reserveOnServer,
  Directory? storage,
  DateTime Function() now = DateTime.now,
}) async {
  if (recipient == null ||
      !_peer.hasMatch(recipient) ||
      payload.type != NotificationType.directMessage ||
      payload.senderId.trim().isEmpty ||
      !HiveService.validMessageId(payload.messageId)) {
    return false;
  }
  final today = notificationDay(now());
  if (push != null) {
    // Older wakeups carry only FCM's send time.
    final day = push.data.containsKey('day')
        ? push.data['day']
        : push.sentTime == null
            ? null
            : notificationDay(push.sentTime!);
    if (push.data['recipientPeerId'] != recipient || day != today) return false;
  }

  try {
    final base = storage ?? await getApplicationSupportDirectory();
    final root = Directory('${base.path}/notification_quota');
    final key = HiveService.inboundKey(payload.senderId, payload.messageId);
    File markerFor(String day) =>
        File('${root.path}/$day/$recipient/${key.replaceFirst(':', '-')}');
    // A push already displayed on this phone needs no second server call.
    if (await markerFor(today).exists()) return false;
    final day = reserveOnServer == null ? today : await reserveOnServer();
    if (day == null || !_date.hasMatch(day)) return false;
    final midnight = DateTime.parse('${day}T00:00:00Z');
    if (notificationDay(midnight) != day) return false;
    final yesterday =
        notificationDay(midnight.subtract(const Duration(days: 1)));
    if (await markerFor(yesterday).exists()) return false;
    final marker = markerFor(day);
    final folder = marker.parent;
    if (!await folder.exists()) {
      if (reserveOnServer == null && await root.exists()) {
        // Refuse to recreate a pruned allowance when a clock moves backwards.
        await for (final entry in root.list(followLinks: false)) {
          final name = _name(entry);
          if (entry is Directory &&
              _date.hasMatch(name) &&
              name.compareTo(day) > 0 &&
              await Directory('${entry.path}/$recipient').exists()) {
            return false;
          }
        }
      }
      await folder.create(recursive: true);
      await _pruneOldDays(root, yesterday);
    }
    if (reserveOnServer != null) {
      // Cloud builds store only a display marker. The server owns every slot.
      await marker.create(exclusive: true);
      return true;
    }

    // Spark has no function. Keep its local-only alerts independent of chat writes.
    File slot(int index) => File('${folder.path}/$index.slot');
    if (await slot(_sparkLimit).exists()) return false;
    // Exclusive creation is atomic across foreground and background isolates.
    await marker.create(exclusive: true);
    final used =
        await folder.list().where((f) => f.path.endsWith('.slot')).length;
    for (var i = used + 1; i <= _sparkLimit; i++) {
      try {
        await slot(i).create(exclusive: true);
      } on PathExistsException {
        continue;
      }
      if (today == notificationDay(now())) return true;
      await marker.delete();
      return false;
    }
    await marker.delete();
  } on Exception {
    // Duplicate message or unavailable storage. Never show an uncounted alert.
  }
  return false;
}
