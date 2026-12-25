import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';
import 'package:nisbat/crypto/secure_storage_service.dart';
import 'package:nisbat/data/local/hive_service.dart';
import 'package:nisbat/domain/entities/message_model.dart';
import 'package:nisbat/domain/entities/notification_payload.dart';
import 'package:nisbat/services/message_queue_manager.dart';
import 'package:nisbat/services/migration_service.dart';
import 'package:nisbat/services/p2p_service.dart';
import 'package:nisbat/services/peer_session.dart';
import 'package:nisbat/services/signaling_service.dart';

class _Channel extends RTCDataChannel {
  final sent = <RTCDataChannelMessage>[];
  @override
  RTCDataChannelState state = RTCDataChannelState.RTCDataChannelConnecting;
  @override
  Future<int> getBufferedAmount() async => 0;
  @override
  Future<void> send(RTCDataChannelMessage message) async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    sent.add(message);
  }

  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Peer extends RTCPeerConnection {
  final channel = _Channel();
  bool remoteSet = false;
  final candidates = <RTCIceCandidate>[];
  @override
  RTCPeerConnectionState? get connectionState => null;
  @override
  Future<RTCDataChannel> createDataChannel(
          String label, RTCDataChannelInit dataChannelDict) async =>
      channel;
  @override
  Future<RTCSessionDescription> createOffer(
          [Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription('offer', 'offer');
  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    onIceCandidate!(RTCIceCandidate('early', '0', 0));
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    remoteSet = true;
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    expect(remoteSet, isTrue);
    candidates.add(candidate);
    channel.state = RTCDataChannelState.RTCDataChannelOpen;
    channel.onDataChannelState!(channel.state);
  }

  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PairingSession implements PeerSession {
  final attempts = <Completer<String>>[];
  final grants = StreamController<({String peer, String? invite})>();
  final invites = <String>[];

  @override
  Future<String> start() {
    final login = Completer<String>();
    attempts.add(login);
    return login.future;
  }

  @override
  Future<String> invite(String uid) async {
    invites.add(uid);
    return '00000000-0000-4000-8000-000000000001';
  }

  @override
  Stream<({String peer, String? invite})> pairedContacts(String me) =>
      grants.stream;

  @override
  void dispose() {
    unawaited(grants.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Mailbox implements SignalingService {
  late void Function(SignalingAnswer) answer;
  final published = <RTCIceCandidate>[];
  @override
  Future<String> createOfferRoom(
          {required RTCSessionDescription offer,
          required String fromPeerId,
          required String toPeerId,
          required String fromX25519PublicKey}) async =>
      'room';
  @override
  Future<void> sendIceCandidate(
          {required String roomId,
          required String senderPeerId,
          required RTCIceCandidate candidate}) async =>
      published.add(candidate);
  @override
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>> listenForAnswer({
    required String roomId,
    required void Function(SignalingAnswer) onAnswer,
    void Function(Object, StackTrace)? onError,
  }) {
    answer = onAnswer;
    return const Stream<DocumentSnapshot<Map<String, dynamic>>>.empty()
        .listen(null);
  }

  @override
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForIceCandidates({
    required String roomId,
    required String myPeerId,
    required void Function(RTCIceCandidate) onCandidate,
    void Function(Object, StackTrace)? onError,
  }) {
    onCandidate(RTCIceCandidate('remote', '0', 0));
    answer(SignalingAnswer(
        roomId: roomId,
        answererPeerId: 'z',
        answererX25519PublicKey: publicKey,
        answer: RTCSessionDescription('answer', 'answer')));
    return const Stream<QuerySnapshot<Map<String, dynamic>>>.empty()
        .listen(null);
  }

  @override
  Future<void> markConnected({required String roomId}) async {}
  @override
  Future<void> deleteRoom(String roomId) async {}
  final presence = StreamController<ActiveChatPresence?>.broadcast();
  final acknowledged = <String>[];
  final removed = <String>[];
  late FutureOr<void> Function(String, Map<String, dynamic>) deliver;
  late String publicKey;

  @override
  Future<void> setActiveChatPeer(
      {required String peerId,
      String? activeChatPeerId,
      String? x25519PublicKey}) async {
    publicKey = x25519PublicKey!;
  }

  @override
  Stream<ActiveChatPresence?> watchActiveChatPeer(String peerId) =>
      presence.stream;

  @override
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForIncomingOffers({
    required String myPeerId,
    required FutureOr<void> Function(SignalingOffer) onOffer,
    void Function(Object, StackTrace)? onError,
  }) =>
          const Stream<QuerySnapshot<Map<String, dynamic>>>.empty()
              .listen(null);

  @override
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForRelayMessages({
    required String myPeerId,
    required FutureOr<void> Function(String, Map<String, dynamic>) onMessage,
  }) {
    deliver = onMessage;
    return const Stream<QuerySnapshot<Map<String, dynamic>>>.empty()
        .listen(null);
  }

  @override
  Future<void> writeRelayAck(
      {required String toPeerId,
      required String msgId,
      required String fromPeerId}) async {
    expect(HiveService.instance.hasReceived(toPeerId, msgId), isTrue);
    acknowledged.add(msgId);
  }

  @override
  Future<void> deleteRelayMessage(
      {required String myPeerId, required String docId}) async {
    removed.add(docId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final hive = HiveService.instance;
  final storage = SecureStorageService.instance;
  late Directory docs;
  const paths = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('nisbat_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(paths, (_) async => docs.path);
    FlutterSecureStorage.setMockInitialValues({});
    await hive.init();
  });

  tearDown(() async {
    await Hive.close();
    await docs.delete(recursive: true);
  });

  test('pairing retries immediately and shares a pending sign-in', () async {
    final session = _PairingSession();
    final service = P2PService(
      hiveService: hive,
      signalingService: _Mailbox(),
      session: session,
    );
    addTearDown(service.dispose);
    final identity = await Ed25519().newKeyPair();
    await service.initialize(identity);
    final first = expectLater(
        service.createPairingCode(), throwsA(isA<TimeoutException>()));
    expect(session.attempts, hasLength(1));
    expect(service.myPeerId, isNull);
    session.attempts.single.completeError(TimeoutException('offline'));
    await first;
    expect(session.invites, isEmpty);
    final retry = service.createPairingCode();
    final concurrent = service.ensureSignedIn();
    expect(session.attempts, hasLength(2));
    final owner = PeerSession.peerIdFor('AliceTest');
    session.attempts.last.complete(owner);
    await concurrent;
    const code = '00000000-0000-4000-8000-000000000001';
    expect(await retry, 'NISBAT:2|$owner|$code');
    expect(session.invites, [service.myPeerId]);
    await service.ensureSignedIn();
    expect(session.attempts, hasLength(2));
    expect(service.signedIn, isTrue);
    final scanner = PeerSession.peerIdFor('BobTest');
    final paired = Completer<void>();
    service.addListener(() {
      if (service.acceptedInvite == code && !paired.isCompleted) {
        paired.complete();
      }
    });
    session.grants.add((peer: scanner, invite: code));
    await paired.future.timeout(const Duration(seconds: 2));
    expect(hive.contactsBox.get(scanner)?.peerId, scanner);
  });

  test('late key unlocks relay, sequence gaps and restarts cannot hide text',
      () async {
    final mailbox = _Mailbox();
    final service = P2PService(hiveService: hive, signalingService: mailbox);
    addTearDown(service.dispose);
    await service.initialize(await Ed25519().newKeyPair());
    final peer = await X25519().newKeyPair();
    final secret = await X25519().sharedSecretKey(
        keyPair: peer,
        remotePublicKey: SimplePublicKey(base64Decode(mailbox.publicKey),
            type: KeyPairType.x25519));
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(secretKey: secret, info: utf8.encode('nisbat-v1-aes-key'));
    final encrypted = await AesGcm.with256bits()
        .encrypt(utf8.encode('hello'), secretKey: key);
    final data = <String, dynamic>{
      'fromPeerId': 'remote',
      'type': 'text',
      'msgId': 'second',
      'seq': 2,
      'payload': base64Encode(encrypted.concatenation()),
      'sentAt': 10,
    };
    await mailbox.deliver('second', data);
    expect(mailbox.removed, isEmpty);
    final saved = hive.messagesBox
        .watch(key: HiveService.inboundKey('remote', 'second'))
        .first;
    mailbox.presence.add(ActiveChatPresence(
        peerId: 'remote',
        activeChatPeerId: null,
        serverUpdatedAtMs: 0,
        clientUpdatedAtMs: 0,
        x25519PublicKey: base64Encode((await peer.extractPublicKey()).bytes)));
    await saved.timeout(const Duration(seconds: 3));
    for (var i = 0; i < 100 && mailbox.removed.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(mailbox.acknowledged, ['second']);
    expect(mailbox.removed, ['second']);
    await mailbox.deliver('second', data);
    expect(hive.messagesBox.length, 1);
    await mailbox.deliver(
        'restart', {...data, 'msgId': 'restart', 'seq': 1, 'sentAt': 20});
    expect(hive.getMessagesForPeer('remote').map((row) => row.id),
        ['second', 'restart']);
    await mailbox.deliver(
        'corrupt', {...data, 'msgId': 'corrupt', 'payload': 'invalid'});
    expect(mailbox.removed, isNot(contains('corrupt')));
    expect(mailbox.acknowledged, isNot(contains('corrupt')));
    await mailbox.presence.close();
  });

  test('a wrong-peer ACK and a retry limit cannot silently discard the queue',
      () async {
    final queue = MessageQueueManager(hive);
    await hive.saveMessage(MessageModel(
        id: 'm',
        peerId: 'b',
        type: 'text',
        content: 'saved',
        timestamp: 1,
        isMe: true,
        status: 'pending'));
    await queue.enqueue(const QueuedMessage(
        id: 'm',
        peerId: 'b',
        type: 'text',
        content: 'saved',
        createdAt: 1,
        updatedAt: 1,
        sequence: 1,
        maxRetries: 1));
    await queue.acknowledge('other', 'm');
    await queue.markRetry('m', delay: Duration.zero);
    expect(queue.getById('m')!.content, 'saved');
    expect(await queue.listPendingForPeer('b'), isEmpty);
    await queue.retryFailed('b', 'm');
    expect(await queue.listPendingForPeer('b'), hasLength(1));
    await queue.acknowledge('b', 'm');
    await queue.markSent('m', ackTimeout: Duration.zero);
    expect(hive.messagesBox.get('m')!.status, 'delivered');
    expect(queue.getById('m'), isNull);
  });

  test('push and local alerts share a stable ID and preserve tap destination',
      () {
    final push =
        NotificationPayload.fromData({'peerId': 'a', 'messageId': 'one'});
    final local = NotificationPayload.fromData(push.toMap());
    final second =
        NotificationPayload.fromData({'senderId': 'a', 'msgId': 'two'});
    expect(local.notificationId, push.notificationId);
    expect(local.messageId, 'one');
    expect(second.notificationId, isNot(push.notificationId));
  });

  test('early ICE, overlapping sends and incomplete media frames', () async {
    final peer = _Peer();
    final mailbox = _Mailbox();
    final service = P2PService(
        hiveService: hive,
        signalingService: mailbox,
        peerFactory: (_) async => peer);
    addTearDown(service.dispose);
    await service.initialize(await Ed25519().newKeyPair());
    await service.connectToPeer('z', '').timeout(const Duration(seconds: 3));
    expect(mailbox.published.single.candidate, 'early');
    expect(peer.candidates.single.candidate, 'remote');
    await Future.wait([
      service.sendTextMessage('z', 'first'),
      service.sendTextMessage('z', 'second')
    ]);
    final channel = peer.channel;
    final source = File('${docs.path}/source.mp4');
    final bytes = List<int>.generate(105000, (i) => i % 253);
    await source.writeAsBytes(bytes);
    await service.sendMedia('z', source);
    await source.delete();
    for (var i = 0; i < 200; i++) {
      if (channel.sent.isNotEmpty &&
          !channel.sent.last.isBinary &&
          jsonDecode(channel.sent.last.text)['type'] == 'media_end') {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final sent = channel.sent.toList();
    expect(
        sent.where((f) => !f.isBinary && jsonDecode(f.text)['type'] == 'text'),
        hasLength(2));
    final chunks = sent.where((f) => f.isBinary).toList();
    expect(chunks.length, greaterThan(1));
    void frame(String type) {
      channel.onMessage!(RTCDataChannelMessage(jsonEncode({
        'type': type,
        'fileId': 'file',
        'msgId': 'received',
        'mime': 'video/mp4',
        'seq': 9,
        'totalChunks': chunks.length,
      })));
    }

    frame('media_start');
    channel.onMessage!(chunks.first);
    frame('media_end');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(hive.hasReceived('z', 'received'), isFalse);
    expect(
        channel.sent
            .where((f) => !f.isBinary && jsonDecode(f.text)['type'] == 'ack'),
        isEmpty);
    final receivedKey = HiveService.inboundKey('z', 'received');
    final saved = hive.messagesBox.watch(key: receivedKey).first;
    frame('media_start');
    for (final chunk in chunks.reversed) {
      channel.onMessage!(chunk);
    }
    frame('media_end');
    await saved.timeout(const Duration(seconds: 3));
    final received = File(hive.messagesBox.get(receivedKey)!.content);
    expect(await received.readAsBytes(), isNot(bytes));
    expect(await hive.attachments.bytes(received), bytes);
    await mailbox.presence.close();
  });

  test('interrupted migration preserves current history and active keys',
      () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) => socket.destroy());
    final receiver = MigrationService();
    final now = DateTime.now();
    final offer = MigrationQrOffer(
        host: '127.0.0.1',
        port: server.port,
        token: base64UrlEncode(Hive.generateSecureKey()),
        issuedAt: now,
        expiresAt: now.add(const Duration(minutes: 1)));
    final oldKey = await storage.readKey('hive_encryption_key');
    await hive.saveMessage(MessageModel(
        id: 'saved',
        peerId: 'peer',
        type: 'text',
        content: 'preserved',
        timestamp: 10,
        isMe: true,
        status: 'pending'));
    await expectLater(receiver.importFromQrCode(receiver.buildQrData(offer)),
        throwsA(isA<Exception>()));
    await Hive.close();
    await hive.init();
    expect(await storage.readKey('hive_encryption_key'), oldKey);
    expect(hive.messagesBox.get('saved')!.content, 'preserved');
    final queue = MessageQueueManager(hive);
    await queue.recoverPending('me');
    expect(queue.getById('saved')!.content, 'preserved');
  });

  test(
      'QR migration restores keys, Hive history and queued attachment after restart',
      () async {
    final identity = base64Encode(Hive.generateSecureKey());
    await hive.recoveryBox.put('archive', {'value': 'preserved'});
    await storage.writeKey('ed25519_private', identity);
    await storage.writeKey(
        'x25519_private', base64Encode(Hive.generateSecureKey()));
    final video = File('${docs.path}/clip.mp4');
    final bytes = List<int>.generate(150000, (i) => i % 256);
    await video.writeAsBytes(bytes);
    await hive.saveMessage(MessageModel(
        id: 'photo',
        peerId: 'peer',
        type: 'video',
        content: video.path,
        timestamp: 10,
        isMe: true));
    await MessageQueueManager(hive).enqueue(QueuedMessage(
        id: 'photo',
        peerId: 'peer',
        type: 'media',
        content: video.path,
        createdAt: 10,
        updatedAt: 10,
        sequence: 1));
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
    final confirmed =
        sender.progressStream.firstWhere((progress) => progress == 100);
    await receiver.importFromQrCode(sender.buildQrData(local));
    await confirmed.timeout(const Duration(seconds: 5));
    await video.delete();
    await hive.messagesBox.clear();
    await storage.writeKey('ed25519_private', 'unrelated');
    await Hive.close();
    await hive.init();
    expect(await storage.readKey('ed25519_private'), identity);
    expect(hive.recoveryBox.get('archive')!['value'], 'preserved');
    final path = hive.messagesBox.get('photo')!.content;
    expect(path, isNot(video.path));
    expect(await File(path).readAsBytes(), isNot(bytes));
    expect(await hive.attachments.bytes(File(path)), bytes);
    expect(MessageQueueManager(hive).getById('photo')!.content, path);
    expect(await File('${docs.path}/keys.json').exists(), isFalse);
  });
}
