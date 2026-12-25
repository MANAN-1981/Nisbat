import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:nisbat/crypto/secure_storage_service.dart' as crypto;
import 'package:nisbat/data/local/attachment_store.dart';
import 'package:nisbat/data/local/hive_service.dart';
import 'package:nisbat/domain/entities/message_model.dart';
import 'package:nisbat/domain/entities/notification_payload.dart';
import 'package:nisbat/lock/lock_service.dart';
import 'package:nisbat/lock/secure_storage_service.dart';
import 'package:nisbat/services/peer_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final hive = HiveService.instance;
  setUp(() async {
    docs = await Directory.systemTemp.createTemp('nisbat_regression_');
    messenger.setMockMethodCallHandler(paths, (_) async => docs.path);
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() async {
    await Hive.close();
    messenger.setMockMethodCallHandler(paths, null);
    await docs.delete(recursive: true);
  });

  test('legacy push cannot put previews into the notification tap payload', () {
    final payload = NotificationPayload.fromData({
      'type': 'direct_message',
      'senderId': 'A',
      'messageId': 'one',
      'preview': 'private',
      'notification_text': 'private',
      'body': 'private',
    });
    expect(payload.toMap(),
        {'type': 'direct_message', 'senderId': 'A', 'messageId': 'one'});
  });

  test(
      'anonymous routes match the Firestore fixture, with strict v2 QR parsing',
      () {
    final peer = PeerSession.peerIdFor('AliceTest');
    expect(peer,
        'ff655e531a0942e71dc7ae81b5efdea7d32d1182a0bba3e84565772d80c1fec6');
    const code = '00000000-0000-4000-8000-000000000001';
    final payload = 'NISBAT:2|$peer|$code';
    expect(PeerSession.parseInvite(payload), (owner: peer, code: code));
    for (final invalid in [
      'NISBAT:$peer|key|$code',
      payload.replaceFirst('2|', '3|'),
      payload.replaceFirst(peer, peer.toUpperCase()),
      payload.replaceFirst('4000-', '1000-'),
      payload.replaceFirst('-8000-', '-0000-'),
      payload.replaceFirst('-', '/'),
      '$payload|extra',
      '$payload\n',
    ]) {
      expect(PeerSession.parseInvite(invalid), isNull);
    }
  });

  test(
      'unsupported legacy rows are archived once and valid rows stay available',
      () async {
    await hive.init();
    final key = await crypto.SecureStorageService.instance
        .readKey('hive_encryption_key');
    await Hive.close();
    const raw = '["legacy","record"]';
    for (final name in ['messages', 'contacts']) {
      final box = await Hive.openBox(name,
          encryptionCipher: HiveAesCipher(base64Decode(key!)));
      await box.put('fixture', raw);
      await box.put('unknown', {'new_field': 'future'});
      await box.put(
          'valid',
          name == 'contacts'
              ? {'peerId': 'valid', 'publicKeyBase64': 'sample'}
              : {'id': 'valid', 'peerId': 'p', 'content': 'kept'});
      await box.close();
    }
    for (var restart = 0; restart < 2; restart++) {
      await hive.init();
      expect(
          hive.messagesBox.get(HiveService.inboundKey('p', 'valid'))!.content,
          'kept');
      expect(hive.contactsBox.get('valid')!.peerId, 'valid');
      expect(hive.recoveryBox.length, 6);
      for (final name in ['messages', 'contacts']) {
        final originals =
            hive.recoveryBox.values.where((row) => row['box'] == name);
        expect(originals.singleWhere((row) => row['key'] == 'fixture')['value'],
            raw);
        expect(originals.singleWhere((row) => row['key'] == 'unknown')['value'],
            {'new_field': 'future'});
      }
      await Hive.close();
    }
    final messages = await Hive.openBox('messages',
        encryptionCipher: HiveAesCipher(base64Decode(key!)));
    await messages.put('fixture', 'second unsupported value');
    await messages.close();
    await hive.init();
    expect(
        hive.recoveryBox.values
            .where((row) => row['box'] == 'messages' && row['key'] == 'fixture')
            .map((row) => row['value']),
        containsAll([raw, 'second unsupported value']));
  });

  test(
      'legacy media conversion, encrypted restart, playback cleanup and integrity',
      () async {
    await hive.init();
    final file = File('${docs.path}/clip.mp4');
    final bytes = List<int>.generate(140000, (i) => i % 251);
    await file.writeAsBytes(bytes);
    await hive.saveMessage(MessageModel(
        id: 'm',
        peerId: 'p',
        type: 'video',
        content: file.path,
        timestamp: 1,
        isMe: false));
    await Hive.close();
    await hive.init();
    final protected = await file.readAsBytes();
    expect(protected.length, greaterThan(bytes.length));
    expect(protected.sublist(0, 128), isNot(bytes.sublist(0, 128)));
    expect(await hive.attachments.bytes(file), bytes);
    await Hive.close();
    await hive.init();
    expect(await file.readAsBytes(), protected);
    final playback = await hive.attachments.playback(file);
    expect(await playback.readAsBytes(), bytes);
    await AttachmentStore.clearPlayback();
    expect(await playback.exists(), isFalse);
    protected[protected.length - 1] ^= 1;
    await file.writeAsBytes(protected);
    await expectLater(hive.attachments.playback(file),
        throwsA(isA<SecretBoxAuthenticationError>()));
    expect(await playback.parent.list().isEmpty, isTrue);
    await file.writeAsBytes(protected.sublist(0, protected.length - 1));
    await expectLater(hive.attachments.bytes(file), throwsFormatException);
  });

  test('incomplete attachment write keeps original and removes staging file',
      () async {
    final store = AttachmentStore(Hive.generateSecureKey());
    final source = File('${docs.path}/photo.jpg');
    await source.writeAsBytes([1, 2, 3]);
    await expectLater(
        store.write(source, 3, Stream.value([1]), replacingLegacy: true),
        throwsFormatException);
    expect(await source.readAsBytes(), [1, 2, 3]);
    expect(await docs.list().length, 1);
  });

  test(
      'passcode attempts, cooldown and reset survive separate service instances',
      () async {
    var time = DateTime.utc(2026);
    LockService service() => LockService.forTesting(() => time);
    await SecureStorageService.instance.savePasscode('123456');
    for (var n = 0; n < 4; n++) {
      expect(await service().authenticateWithPasscode('000000'),
          AuthResult.failure);
    }
    expect(await service().authenticateWithPasscode('000000'),
        AuthResult.lockedOut);
    final restarted = service();
    await restarted.initialize();
    expect(restarted.lockoutRemaining, const Duration(seconds: 30));
    expect(await restarted.authenticateWithPasscode('123456'),
        AuthResult.lockedOut);
    time = time.add(const Duration(seconds: 31));
    expect(
        await restarted.authenticateWithPasscode('123456'), AuthResult.success);
    expect(await SecureStorageService.instance.readRetries(), (0, null));
    expect(
        await service().authenticateWithPasscode('000000'), AuthResult.failure);
  });

  test(
      'overlapping passcode attempts are serialized and unreadable storage fails closed',
      () async {
    final lock = LockService.forTesting(DateTime.now);
    final first = lock.authenticateWithPasscode('000000');
    expect(await lock.authenticateWithPasscode('123456'), AuthResult.cancelled);
    expect(await first, AuthResult.failure);
    FlutterSecureStorage.setMockInitialValues(
        {'lock_retry_state_v1': 'invalid'});
    expect(await lock.authenticateWithPasscode('123456'), AuthResult.lockedOut);
    expect(lock.isLocked, isTrue);
  });
}
