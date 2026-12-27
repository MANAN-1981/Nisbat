import 'dart:io';
import 'dart:isolate';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nisbat/domain/entities/notification_payload.dart';
import 'package:nisbat/services/notification_quota.dart';
import 'package:nisbat/services/notification_service.dart';

final _alice = 'a' * 64;
final _bob = 'b' * 64;
final _today = DateTime.utc(2026, 12, 26, 23, 59, 59);

NotificationPayload _message(int id, [String sender = 'sender']) =>
    NotificationPayload(
      type: NotificationType.directMessage,
      senderId: sender,
      messageId: 'message$id',
    );

RemoteMessage _push(String recipient, {Object? day, DateTime? sent}) =>
    RemoteMessage(
      data: {'recipientPeerId': recipient, if (day != null) 'day': day},
      sentTime: sent,
    );

Future<List<bool>> _burst(String path, int start) => Future.wait([
      for (var i = start; i < start + 40; i++)
        reserveNotification(
          _alice,
          _message(i),
          storage: Directory(path),
          now: () => _today,
          push: i.isEven ? _push(_alice, day: '2026-12-26') : null,
        ),
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory storage;
  late DateTime now;

  setUp(() async {
    storage = await Directory.systemTemp.createTemp('nisbat_notifications_');
    now = _today;
  });
  tearDown(() => storage.delete(recursive: true));

  Future<bool> reserve(String? recipient, int id, {RemoteMessage? push}) =>
      reserveNotification(recipient, _message(id),
          storage: storage, now: () => now, push: push);

  test('two isolates share 50 slots across push and direct alerts', () async {
    final path = storage.path;
    now = _today.subtract(const Duration(days: 1));
    expect(await reserve(_alice, 0), isTrue);
    now = _today;
    final batches = await Future.wait([
      Isolate.run(() => _burst(path, 0)),
      Isolate.run(() => _burst(path, 40)),
    ]);
    expect(batches.expand((b) => b).where((shown) => shown), hasLength(50));
    expect(await reserve(_alice, 81), isFalse);
    expect(await reserve(_bob, 81), isTrue);
    final files = Directory('$path/notification_quota/2026-12-26/$_alice');
    expect(await files.list().length, 100); // One marker and slot per alert.
    now = now.add(const Duration(seconds: 1));
    expect(await reserve(_alice, 81), isTrue);
    final days =
        await Directory('${storage.path}/notification_quota').list().toList();
    expect(
        days.map((dir) => dir.uri.pathSegments.where((s) => s.isNotEmpty).last),
        unorderedEquals(['2026-12-26', '2026-12-27']));
  });

  test('a clock correction cannot reopen a full local allowance', () async {
    for (var i = 1; i <= 50; i++) {
      expect(await reserve(_alice, i), isTrue);
    }
    expect(await reserve(_alice, 51), isFalse);
    for (final days in [1, 5]) {
      now = _today.add(Duration(days: days));
      expect(await reserve(_alice, 51 + days), isTrue);
      now = _today;
      expect(await reserve(_alice, 60), isFalse);
    }
  });

  test('midnight resets the count but retains yesterday’s display markers',
      () async {
    expect(await reserve(_alice, 1, push: _push(_alice, day: '2026-12-26')),
        isTrue);
    now = now.add(const Duration(seconds: 2));
    expect(await reserve(_alice, 1), isFalse);
    expect(await reserve(_bob, 1), isTrue);
    for (var i = 2; i <= 51; i++) {
      expect(await reserve(_alice, i), isTrue);
    }
    expect(await reserve(_alice, 52), isFalse);
  });

  test('the server owns the cloud allowance even when the device date changes',
      () async {
    var requests = 0;
    Future<bool> claim(int id, String? day) =>
        reserveNotification(_alice, _message(id),
            storage: storage,
            now: () => now,
            reserveOnServer: () async {
              requests++;
              return day;
            });
    expect(await claim(1, '2026-12-26'), isTrue);
    expect(await claim(1, '2026-12-26'), isFalse);
    expect(requests, 1);
    now = now.add(const Duration(days: 2));
    expect(await claim(2, null), isFalse);
    expect(await claim(2, 'invalid'), isFalse);
    expect(await claim(2, '2026-02-30'), isFalse);
    expect(await claim(2, '2026-12-26'), isTrue);
    expect(await claim(1, '2026-12-27'), isFalse);
    expect(
        await reserveNotification(_alice, _message(3),
            storage: storage,
            reserveOnServer: () async =>
                throw const SocketException('offline')),
        isFalse);
    final files =
        await storage.list(recursive: true).where((e) => e is File).toList();
    expect(files, hasLength(2));
    expect(files.any((f) => f.path.endsWith('.slot')), isFalse);
  });

  test('failed credentials do not stop the next wakeup request', () async {
    // No Firebase app exists in this test. Each request should reach sign-in.
    final original = debugPrint;
    var failures = 0;
    try {
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message == 'Wakeup unavailable') failures++;
      };
      for (var i = 0; i < 51; i++) {
        await NotificationService.instance.enqueueOfflineWakeup(
          recipientPeerId: _bob,
          senderPeerId: _alice,
          messageId: '12345678-1234-4567-8123-${i.toString().padLeft(12, '0')}',
        );
      }
    } finally {
      debugPrint = original;
    }
    expect(failures, NotificationService.pushWakeups ? 51 : 0);
  });

  test(
      'concurrent cloud deliveries create a single display marker, no local count',
      () async {
    final deliveries = await Future.wait([
      for (var i = 0; i < 12; i++)
        reserveNotification(_alice, _message(42),
            storage: storage,
            now: () => now,
            push: _push(_alice, day: '2026-12-26'),
            reserveOnServer: () async => '2026-12-26'),
    ]);
    expect(deliveries.where((ok) => ok), hasLength(1));
    expect(
        await reserveNotification(_alice, _message(42),
            storage: storage,
            now: () => now,
            reserveOnServer: () async =>
                fail('Duplicate contacted the server')),
        isFalse);
    final files =
        await storage.list(recursive: true).where((f) => f is File).toList();
    expect(files, hasLength(1));
    expect(files.single.path, isNot(endsWith('.slot')));
  });

  test('a reservation crossing UTC midnight cannot display the old alert',
      () async {
    final tomorrow = _today.add(const Duration(seconds: 1));
    var checks = 0;
    final allowed = await reserveNotification(_alice, _message(1),
        storage: storage, now: () => checks++ == 0 ? _today : tomorrow);
    expect(allowed, isFalse);
    now = tomorrow;
    expect(await reserve(_alice, 1), isTrue);
  });

  test('push and direct duplicates count once per sender and message',
      () async {
    final results = await Future.wait([
      reserve(_alice, 1, push: _push(_alice, day: '2026-12-26')),
      reserve(_alice, 1),
    ]);
    expect(results.where((shown) => shown), hasLength(1));
    expect(
        await reserveNotification(_alice, _message(1, 'another'),
            storage: storage, now: () => now),
        isTrue);
    for (var i = 3; i <= 50; i++) {
      expect(await reserve(_alice, i), isTrue);
    }
    expect(await reserve(_alice, 51), isFalse);
  });

  test(
      'push must match this recipient and UTC day, including legacy send times',
      () async {
    for (final push in [
      _push(_bob, day: '2026-12-26'),
      _push(_alice, day: '2026-12-25'),
      _push(_alice, day: '2026-12-27'),
      _push(_alice, day: 123, sent: now),
      _push(_alice, sent: now.subtract(const Duration(days: 1))),
      _push(_alice),
    ]) {
      expect(await reserve(_alice, 1, push: push), isFalse);
    }
    expect(await reserve(_alice, 1, push: _push(_alice, sent: now.toLocal())),
        isTrue);
  });

  test('invalid identity and unavailable storage fail closed', () async {
    expect(await reserve(null, 1), isFalse);
    expect(await reserve('../', 1), isFalse);
    await File('${storage.path}/notification_quota').create();
    expect(await reserve(_alice, 1), isFalse);
  });
}
