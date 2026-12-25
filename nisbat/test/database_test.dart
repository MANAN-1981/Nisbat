import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:nisbat/crypto/secure_storage_service.dart';
import 'package:nisbat/data/local/hive_service.dart';
import 'package:nisbat/domain/entities/message_ack.dart';
import 'package:nisbat/domain/entities/message_model.dart';
import 'package:nisbat/services/message_queue_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final hive = HiveService.instance;
  final storage = SecureStorageService.instance;
  final queue = MessageQueueManager(hive);
  late Directory docs;
  late String key;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('nisbat_db_');
    messenger.setMockMethodCallHandler(paths, (_) async => docs.path);
    FlutterSecureStorage.setMockInitialValues({});
    await hive.init();
    key = (await storage.readKey('hive_encryption_key'))!;
  });
  tearDown(() async {
    await Hive.close();
    messenger.setMockMethodCallHandler(paths, null);
    await docs.delete(recursive: true);
  });

  Future<void> restart() async {
    await Hive.close();
    await hive.init();
    await queue.recoverPending('local');
  }

  MessageModel row(String peer, String id,
          {bool sentByMe = false, String status = 'pending'}) =>
      MessageModel(
          id: id,
          peerId: peer,
          isMe: sentByMe,
          content: 'body $peer',
          type: 'text',
          timestamp: 100,
          status: status,
          sequence: 7);

  test('same ID across peers and directions stays isolated across restarts',
      () async {
    await hive.saveMessage(row('alice', 'shared', sentByMe: true));
    await hive.saveMessage(row('alice', 'shared'));
    await hive.saveMessage(row('bob', 'shared'));
    await hive.inboundDedupBox.put('shared', 10);
    await restart();
    expect(hive.getMessagesForPeer('alice'), hasLength(2));
    expect(hive.getMessagesForPeer('bob').single.content, 'body bob');
    expect(hive.hasReceived('bob', 'shared'), isTrue);
    expect(hive.hasReceived('third', 'shared'), isFalse);
    expect(queue.getById('shared')?.content, 'body alice');
    expect(
        hive.outboundQueueBox.get('shared')!.containsKey('content'), isFalse);
    await queue.acknowledge('bob', 'shared');
    expect(queue.getById('shared'), isNotNull);
    await queue.acknowledge('alice', 'shared');
    expect(hive.messagesBox.get('shared')?.status, 'delivered');
    expect(hive.messagesBox.length, 3);
  });

  test(
      'legacy key migration preserves direction, status, sequence and contact identity',
      () async {
    await hive.appMetaBox.delete(HiveService.schemaKey);
    await Hive.close();
    Future<Box> open(String name) =>
        Hive.openBox(name, encryptionCipher: HiveAesCipher(base64Decode(key)));
    final contacts = await open('contacts');
    await contacts.put(4, {'peerId': ' Alice ', 'name': 'Alice'});
    await contacts.close();
    final history = await open('messages');
    await history.put(1, {
      'message_id': 'out',
      'conversation_id': 'Alice',
      'is_me': 1,
      'content': 'queued text',
      'status': 'pending',
      'seq': 23,
      'timestamp': 100
    });
    await history.put('legacy', row('Alice', 'inbound'));
    await history.close();
    final outbox = await open('outbound_queue');
    await outbox.put(
        'out',
        jsonEncode({
          'id': 'out',
          'peerId': 'Alice',
          'type': 'text',
          'createdAt': 100,
          'content': 'queued text',
          'sequence': 23,
          'retryCount': 2
        }));
    await outbox.put('broken', 'invalid');
    await outbox.close();
    await restart();
    expect(hive.appMetaBox.get(HiveService.schemaKey), '2');
    expect(hive.contactsBox.get('alice')!.nickname, 'Alice');
    expect(hive.hasReceived('alice', 'inbound'), isTrue);
    expect(hive.messagesBox.get('out')!.sequence, 23);
    expect(queue.getById('out')!.retryCount, 2);
    expect(hive.outboundQueueBox.get('out')!.containsKey('content'), isFalse);
    expect(hive.recoveryBox.values.any((r) => r['value'] == 'invalid'), isTrue);
    final archived = hive.recoveryBox.length;
    await restart();
    expect(hive.messagesBox.length, 2);
    expect(hive.recoveryBox.length, archived);
    expect(hive.outboundQueueBox.length, 1);
  });

  test(
      'committed receipt overrides stale retry entry, unrelated sent history stays sent',
      () async {
    await hive.saveMessage(row('alice', 'm', sentByMe: true));
    await hive.saveMessage(row('bob', 'old', sentByMe: true, status: 'sent'));
    await queue.recoverPending('local');
    expect(queue.getById('old'), isNull);
    await hive.pruneOldAcks();
    expect(hive.getAck('m', 'alice'), isNotNull);
    await hive.updateAckState('m', 'alice', AckState.delivered);
    await restart();
    expect(hive.messagesBox.get('m')!.status, 'delivered');
    expect(hive.outboundQueueBox.isEmpty, isTrue);
    await restart();
    expect(hive.outboundQueueBox.isEmpty, isTrue);
  });

  test(
      'queue-only history is restored and conflicting rows never cross conversations',
      () async {
    await hive.outboundQueueBox.put('orphan', {
      'id': 'orphan',
      'type': 'text',
      'content': 'recovered',
      'createdAt': 98,
      'peerId': 'alice'
    });
    await hive.saveMessage(row('bob', 'conflict', sentByMe: true));
    await hive.outboundQueueBox.put('conflict', {
      'id': 'conflict',
      'type': 'text',
      'content': 'wrong peer',
      'createdAt': 70,
      'peerId': 'alice'
    });
    await restart();
    expect(hive.messagesBox.get('orphan')!.content, 'recovered');
    expect(queue.getById('conflict')!.content, 'body bob');
    expect((await queue.listPendingForPeer('alice')).single.id, 'orphan');
    expect(
        hive.recoveryBox.values.any((row) => row['key'] == 'conflict'), isTrue);
    expect(hive.getAck('orphan', 'alice')!.fromPeerId, 'local');
  });

  test(
      'a delayed message is unread even when its sender timestamp predates the last read',
      () async {
    await hive.markChatRead('alice');
    await hive.saveMessage(row('alice', 'late'));
    await restart();
    expect(hive.getUnreadCountForPeer('alice'), 1);
    final received = hive.getMessagesForPeer('alice').single;
    expect(received.timestamp, 100);
    await hive.markChatRead('alice',
        timestamp: hive.timelineTimestamp(received));
    await hive.saveMessage(row('alice', 'late'));
    await restart();
    expect(hive.getUnreadCountForPeer('alice'), 0);
    await hive.saveMessage(row('alice', 'late2'));
    expect(hive.getUnreadCountForPeer('alice'), 1);
  });

  test('offline reads survive restart without creating chat history', () async {
    await hive.saveMessage(row('alice', 'first'));
    await hive.saveMessage(row('alice', 'last'));
    const receipt = QueuedMessage(
      id: 'receipt',
      peerId: 'alice',
      type: 'read',
      sequence: 0,
      createdAt: 100,
      updatedAt: 100,
      content: '["first","last"]',
    );
    await expectLater(
        queue.enqueue(receipt.copyWith(peerId: 'bob')), throwsStateError);
    await expectLater(queue.enqueue(receipt.copyWith(content: '["in:wrong"]')),
        throwsFormatException);
    await queue.enqueue(receipt);
    await restart();
    expect(hive.messagesBox.length, 2);
    expect(hive.messagesBox.get('receipt'), isNull);
    expect((await queue.listPendingForPeer('alice')).single.content,
        receipt.content);
    await queue.acknowledge('bob', 'receipt');
    expect(queue.getById('receipt'), isNotNull);
    await queue.acknowledge('alice', 'receipt');
    await restart();
    expect(hive.outboundQueueBox.isEmpty, isTrue);
    expect(hive.messagesBox.length, 2);
  });

  test('missing encryption key leaves the database unchanged', () async {
    await hive.saveMessage(row('alice', 'r'));
    final file = File(hive.messagesBox.path!);
    await Hive.close();
    final before = await file.readAsBytes();
    await storage.deleteKey('hive_encryption_key');
    await expectLater(hive.init(), throwsStateError);
    expect(await storage.readKey('hive_encryption_key'), isNull);
    expect(await file.readAsBytes(), before);
    await storage.writeKey('hive_encryption_key', key);
    await restart();
    expect(hive.hasReceived('alice', 'r'), isTrue);
  });

  test('unsupported future versions are not rewritten', () async {
    await hive.appMetaBox.put(HiveService.schemaKey, '99');
    await Hive.close();
    await expectLater(hive.init(), throwsFormatException);
    expect(hive.appMetaBox.get(HiveService.schemaKey), '99');
    expect(Hive.isBoxOpen('messages'), isFalse);
  });
}
