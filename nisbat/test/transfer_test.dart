import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:nisbat/crypto/secure_storage_service.dart';
import 'package:nisbat/data/local/hive_service.dart';
import 'package:nisbat/domain/entities/message_model.dart';
import 'package:nisbat/services/migration_service.dart';
import 'package:uuid/uuid.dart';

// Inject a real concurrent write or simulate an incomplete legacy manifest.
class _SnapshotBox<T> implements Box<T> {
  _SnapshotBox(this.source, {this.onFlush, this.hideValues = false});
  final Box<T> source;
  final Future<void> Function()? onFlush;
  final bool hideValues;
  @override
  String get name => source.name;
  @override
  String? get path => source.path;
  @override
  Stream<BoxEvent> watch({dynamic key}) => source.watch(key: key);
  @override
  Iterable<T> get values => hideValues ? <T>[] : source.values;
  @override
  Future<void> flush() async {
    await source.flush();
    await onFlush?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final storage = SecureStorageService.instance;
  final hive = HiveService.instance;
  late Directory docs;

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('nisbat_transfer_test_');
    messenger.setMockMethodCallHandler(paths, (_) async => docs.path);
    FlutterSecureStorage.setMockInitialValues({});
    await hive.init();
    for (final key in ['ed25519_private', 'x25519_private']) {
      await storage.writeKey(key, base64Encode(Hive.generateSecureKey()));
    }
  });

  tearDown(() async {
    await Hive.close();
    messenger.setMockMethodCallHandler(paths, null);
    await docs.delete(recursive: true);
  });

  Future<void> restart() async {
    await Hive.close();
    await hive.init();
  }

  Future<MigrationService> transfer() async {
    final sender = MigrationService();
    final receiver = MigrationService();
    addTearDown(sender.stopWaiting);
    final offer = await sender.startQrExportSession();
    final local = MigrationQrOffer(
        host: '127.0.0.1',
        port: offer.port,
        token: offer.token,
        issuedAt: offer.issuedAt,
        expiresAt: offer.expiresAt);
    await receiver.importFromQrCode(sender.buildQrData(local));
    return receiver;
  }

  Future<void> saveImage(File file) => hive.saveMessage(MessageModel(
      id: 'image',
      peerId: 'peer',
      type: 'image',
      content: file.path,
      timestamp: 2,
      isMe: false,
      status: 'received'));

  test('export retries a concurrent write and isolates each restored profile',
      () async {
    expect(storage.requiresPairing, isFalse);
    await hive.appMetaBox.put('removed:old', 'pending');
    final file = File('${docs.path}/arrival.png');
    var attempts = 0;
    hive.contactsBox = _SnapshotBox(hive.contactsBox, onFlush: () async {
      if (++attempts > 1) return;
      await hive.attachments.write(file, 3, Stream.value([1, 2, 3]));
      await saveImage(file);
    });
    final receiver = await transfer();
    expect(attempts, 2);
    expect(receiver.missingAttachments, 0);
    final original = hive.messagesBox.values.single;
    expect(original.receivedAt, isNotNull);
    expect(storage.profile, isEmpty);
    await restart();
    final first = storage.profile;
    expect(storage.requiresPairing, isTrue);
    expect(hive.appMetaBox.get('removed:old'), 'revoked');
    final restored = hive.messagesBox.values.single;
    expect(restored.receivedAt, original.receivedAt);
    expect(await hive.attachments.bytes(File(restored.content)), [1, 2, 3]);
    expect(await file.exists(), isTrue);
    await restart();
    expect(storage.profile, first);
    await transfer();
    await restart();
    expect(storage.requiresPairing, isTrue);
    expect(storage.profile, isNot(first));
    expect(await File(restored.content).exists(), isTrue);
    final managed = await storage.mediaDirectory(docs);
    expect(
        managed.parent.path, Directory('${docs.path}/${storage.profile}').path);
  });

  test('an omitted manifest entry does not replace the active profile',
      () async {
    await saveImage(File('${docs.path}/missing.png'));
    hive.messagesBox = _SnapshotBox(hive.messagesBox, hideValues: true);
    await expectLater(transfer(), throwsFormatException);
    await restart();
    expect(storage.profile, isEmpty);
    expect(hive.messagesBox.values.single.content, endsWith('missing.png'));
  });

  test('an explicitly unavailable source attachment is counted', () async {
    await saveImage(File('${docs.path}/missing.png'));
    expect((await transfer()).missingAttachments, 1);
    await restart();
    expect(hive.messagesBox.values.single.content, isEmpty);
  });

  test('startup reclaims only abandoned app-managed files', () async {
    final media = await storage.mediaDirectory(docs);
    Future<File> create(Directory dir, String name) =>
        File('${dir.path}/$name').writeAsString('keep');
    final orphan = await create(media, '${const Uuid().v4()}.png');
    final part = await create(
        media, '${const Uuid().v4()}.mp4.${const Uuid().v4()}.part');
    final archived = await create(media, '${const Uuid().v4()}.jpg');
    final other = await create(docs, '${const Uuid().v4()}.png');
    final unknown = await create(media, 'original.jpg');
    final retained = File('${media.path}/${const Uuid().v4()}.png');
    await hive.attachments.write(retained, 3, Stream.value([1, 2, 3]));
    await saveImage(retained);
    await hive.recoveryBox.add({
      'value': {'content': archived.path}
    });
    await restart();
    expect(await orphan.exists(), isFalse);
    expect(await part.exists(), isFalse);
    for (final file in [archived, other, unknown, retained]) {
      expect(await file.exists(), isTrue);
    }
    expect(await hive.attachments.bytes(retained), [1, 2, 3]);
    await hive.protectMedia();
    expect(hive.pendingMediaProtection, 0);
  });
}
