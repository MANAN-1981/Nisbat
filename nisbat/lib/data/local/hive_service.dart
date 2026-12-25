import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';

import '../../crypto/secure_storage_service.dart';
import '../../domain/entities/contact_model.dart';
import '../../domain/entities/message_ack.dart';
import '../../domain/entities/message_model.dart';
import 'attachment_store.dart';

class HiveService {
  HiveService._();

  static final HiveService instance = HiveService._();

  static const String _keyName = 'hive_encryption_key';
  static const String _chatReadsBoxName = 'chat_reads';
  static const String _outboundQueueBoxName = 'outbound_queue';
  static const String _inboundDedupBoxName = 'inbound_dedup';
  static const String _localNicknamesBoxName = 'local_nicknames';
  static const String _appMetaBoxName = 'app_meta';
  static const String _lastSeenReleaseVersionKey = 'last_seen_release_version';

  static const schemaVersion = 2;
  static const schemaKey = 'schema_version';

  static void checkSchema(Object? value) {
    if (value != null && value != '1' && value != '$schemaVersion') {
      throw const FormatException(
          'Unsupported Nisbat database version. Update the app.');
    }
  }

  static String inboundKey(String peerId, String id) {
    final identity = jsonEncode([peerId.trim().toLowerCase(), id]);
    return 'in:${sha256.convert(utf8.encode(identity))}';
  }

  late Box<ContactModel> contactsBox;
  late Box<MessageModel> messagesBox;
  late Box<MessageAck> messageAcksBox;
  late Box<int> chatReadBox;
  late Box<Map> outboundQueueBox;
  late Box<int> inboundDedupBox;
  late Box<String> localNicknamesBox;
  late Box<String> appMetaBox;
  late Box<Map> recoveryBox;
  late AttachmentStore attachments;
  int pendingMediaProtection = 0;

  Future<void> protectMedia() async {
    final docs = await getApplicationDocumentsDirectory();
    final paths = {
      for (final m in messagesBox.values)
        if (m.type == 'image' || m.type == 'video') m.content,
      for (final item in outboundQueueBox.values)
        if (item['type'] == 'media' && item['content'] is String)
          item['content'] as String,
    };
    pendingMediaProtection = 0;
    for (final path in paths.where((p) => p.isNotEmpty)) {
      try {
        await attachments.protectLegacy(File(path), docs);
      } on Exception {
        // Keep history usable if a damaged file or insufficient storage blocks conversion.
        pendingMediaProtection++;
      }
    }
  }

  bool _isInitialized = false;
  int _lastArrival = 0;

  Future<void> init() async {
    _isInitialized = false;
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final storage = SecureStorageService.instance;
      await storage.loadProfile();
      final directory = storage.profile.isEmpty
          ? docsDir
          : Directory('${docsDir.path}/${storage.profile}');
      Hive.init(directory.path);
      _registerAdapters();

      final encryptionKey = await _loadOrCreateEncryptionKey(directory);
      final cipher = HiveAesCipher(encryptionKey);
      appMetaBox = await Hive.openBox<String>(_appMetaBoxName,
          encryptionCipher: cipher, crashRecovery: false);
      checkSchema(appMetaBox.get(schemaKey));
      attachments = AttachmentStore(encryptionKey);
      recoveryBox = await Hive.openBox<Map>('legacy_recovery',
          encryptionCipher: cipher, crashRecovery: false);

      // Accept legacy JSON before opening the corresponding typed boxes.
      for (final name in ['contacts', 'messages', _outboundQueueBoxName]) {
        final box = await Hive.openBox(name,
            encryptionCipher: cipher, crashRecovery: false);
        try {
          if (name == 'contacts') {
            await _migrateContactsBoxIfNeeded(box);
          } else if (name == 'messages') {
            await _migrateMessagesBoxIfNeeded(box);
          } else {
            await _migrateQueueRows(box);
          }
        } finally {
          await box.close();
        }
      }

      contactsBox = await Hive.openBox<ContactModel>(
        'contacts',
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      messagesBox = await Hive.openBox<MessageModel>(
        'messages',
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      messageAcksBox = await Hive.openBox<MessageAck>(
        'message_acks',
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      chatReadBox = await Hive.openBox<int>(
        _chatReadsBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      outboundQueueBox = await Hive.openBox<Map>(
        _outboundQueueBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      inboundDedupBox = await Hive.openBox<int>(
        _inboundDedupBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      _lastArrival = inboundDedupBox.values.fold<int>(0, max);
      localNicknamesBox = await Hive.openBox<String>(
        _localNicknamesBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      await protectMedia();
      if (appMetaBox.get(schemaKey) != '$schemaVersion') {
        await appMetaBox.put(schemaKey, '$schemaVersion');
        await appMetaBox.flush();
      }
      _isInitialized = true;
    } catch (error, stackTrace) {
      debugPrint('HiveService.init failed: $error\n$stackTrace');
      rethrow;
    }
  }

  bool hasReceived(String peerId, String id) =>
      _isInitialized &&
      id.isNotEmpty &&
      messagesBox.containsKey(inboundKey(peerId, id));

  int timelineTimestamp(MessageModel row) {
    if (row.isMe) return row.timestamp;
    final key = row.key ?? inboundKey(row.peerId, row.id);
    return inboundDedupBox.get(key) ?? row.timestamp;
  }

  Future<void> saveContact(ContactModel contact) async {
    try {
      await contactsBox.put(contact.peerId, contact);
    } catch (error, stackTrace) {
      debugPrint('HiveService.saveContact failed: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<void> saveMessage(MessageModel message) async {
    try {
      if (message.id.isEmpty ||
          message.peerId.trim().isEmpty ||
          utf8.encode(message.id).length > 200 ||
          message.id.startsWith('in:') ||
          !['text', 'image', 'video'].contains(message.type)) {
        throw const FormatException('Invalid message identity or type');
      }
      final key =
          message.isMe ? message.id : inboundKey(message.peerId, message.id);
      final existing = messagesBox.get(key);
      if (existing != null &&
          (existing.peerId != message.peerId ||
              existing.isMe != message.isMe ||
              existing.content != message.content ||
              existing.type != message.type)) {
        throw StateError('Conflicting message identity');
      }
      if (existing != null) return;
      if (!message.isMe) {
        // Sender clocks and offline delivery cannot determine local unread state.
        _lastArrival = max(DateTime.now().millisecondsSinceEpoch,
            max(_lastArrival, getLastReadTimestamp(message.peerId)) + 1);
        await inboundDedupBox.put(key, _lastArrival);
      }
      await messagesBox.put(key, message);
    } catch (error, stackTrace) {
      debugPrint('HiveService.saveMessage failed: $error\n$stackTrace');
      rethrow;
    }
  }

  String _ackKey(String id, String peer) {
    final key = '${id}_${_normalizePeerId(peer)}';
    return utf8.encode(key).length <= 255 ? key : 'ack:${inboundKey(peer, id)}';
  }

  Future<void> storeAck(MessageAck ack) async {
    try {
      final key = _ackKey(ack.messageId, ack.toPeerId);
      await messageAcksBox.put(key, ack);
    } catch (error, stackTrace) {
      debugPrint('HiveService.storeAck failed: $error\n$stackTrace');
      rethrow;
    }
  }

  MessageAck? getAck(String messageId, String peerId) {
    final ack = messageAcksBox.get(_ackKey(messageId, peerId));
    if (ack == null ||
        ack.messageId != messageId ||
        _normalizePeerId(ack.toPeerId) != _normalizePeerId(peerId)) {
      return null;
    }
    return ack;
  }

  Future<void> updateAckState(
    String messageId,
    String peerId,
    AckState state, {
    String? failureReason,
  }) async {
    final key = _ackKey(messageId, peerId);
    final existing = getAck(messageId, peerId);
    if (existing == null) {
      return;
    }

    if (existing.state == AckState.read ||
        (existing.state == AckState.delivered && state != AckState.read)) {
      return;
    }
    final deliveredAt = state.isDelivered
        ? existing.deliveredAt ?? DateTime.now().millisecondsSinceEpoch
        : existing.deliveredAt;
    final updated = existing.copyWith(
      state: state,
      deliveredAt: deliveredAt,
      failureReason: failureReason,
    );
    await messageAcksBox.put(key, updated);
  }

  Future<void> pruneOldAcks({Duration maxAge = const Duration(days: 7)}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final keysToDelete = <dynamic>[];
    for (final key in messageAcksBox.keys) {
      final ack = messageAcksBox.get(key);
      if (ack == null) {
        continue;
      }
      if (ack.state.isDelivered &&
          !outboundQueueBox.containsKey(ack.messageId) &&
          now - (ack.deliveredAt ?? ack.sentAt) > maxAge.inMilliseconds) {
        keysToDelete.add(key);
      }
    }
    if (keysToDelete.isNotEmpty) {
      await messageAcksBox.deleteAll(keysToDelete);
    }
  }

  Future<void> markChatRead(String peerId, {int? timestamp}) async {
    final normalizedPeerId = _normalizePeerId(peerId);
    final readAt = timestamp ?? DateTime.now().millisecondsSinceEpoch;
    final existing = chatReadBox.get(normalizedPeerId) ?? 0;
    if (readAt <= existing) {
      return;
    }

    try {
      await chatReadBox.put(normalizedPeerId, readAt);
    } catch (error, stackTrace) {
      debugPrint('HiveService.markChatRead failed: $error\n$stackTrace');
      rethrow;
    }
  }

  int getLastReadTimestamp(String peerId) {
    final normalizedPeerId = _normalizePeerId(peerId);
    return chatReadBox.get(normalizedPeerId) ?? 0;
  }

  Future<void> clearChatReadState(String peerId) async {
    final normalizedPeerId = _normalizePeerId(peerId);
    try {
      await chatReadBox.delete(normalizedPeerId);
    } catch (error, stackTrace) {
      debugPrint('HiveService.clearChatReadState failed: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<void> setLocalNickname(String peerId, String? nickname) async {
    if (!_isInitialized) {
      return;
    }
    final normalizedPeerId = _normalizePeerId(peerId);
    final trimmed = nickname?.trim() ?? '';
    try {
      if (trimmed.isEmpty) {
        await localNicknamesBox.delete(normalizedPeerId);
      } else {
        await localNicknamesBox.put(normalizedPeerId, trimmed);
      }
    } catch (error, stackTrace) {
      debugPrint('HiveService.setLocalNickname failed: $error\n$stackTrace');
      rethrow;
    }
  }

  String? getLocalNickname(String peerId) {
    if (!_isInitialized) {
      return null;
    }
    final normalizedPeerId = _normalizePeerId(peerId);
    final value = localNicknamesBox.get(normalizedPeerId)?.trim();
    if (value == null || value.isEmpty) {
      return null;
    }
    return value;
  }

  String resolveDisplayNameForPeer(
    String peerId, {
    String? fallbackName,
  }) {
    if (!_isInitialized) {
      final fallback = fallbackName?.trim() ?? '';
      if (fallback.isNotEmpty) {
        return fallback;
      }
      final shortId = peerId.length >= 6 ? peerId.substring(0, 6) : peerId;
      return shortId.isEmpty ? 'Unknown sender' : 'Contact $shortId';
    }

    final localNickname = getLocalNickname(peerId);
    if (localNickname != null && localNickname.isNotEmpty) {
      return localNickname;
    }

    final direct = contactsBox.get(peerId);
    if (direct != null && direct.nickname.trim().isNotEmpty) {
      return direct.nickname.trim();
    }

    final normalized = _normalizePeerId(peerId);
    for (final contact in contactsBox.values.whereType<ContactModel>()) {
      if (_normalizePeerId(contact.peerId) == normalized &&
          contact.nickname.trim().isNotEmpty) {
        return contact.nickname.trim();
      }
    }

    final fallback = fallbackName?.trim() ?? '';
    if (fallback.isNotEmpty) {
      return fallback;
    }

    final shortId = peerId.length >= 6 ? peerId.substring(0, 6) : peerId;
    return shortId.isEmpty ? 'Unknown sender' : 'Contact $shortId';
  }

  ContactModel? findContactByPeerId(String peerId) {
    if (!_isInitialized) {
      return null;
    }
    final direct = contactsBox.get(peerId);
    if (direct != null) {
      return direct;
    }

    final normalized = _normalizePeerId(peerId);
    for (final contact in contactsBox.values.whereType<ContactModel>()) {
      if (_normalizePeerId(contact.peerId) == normalized) {
        return contact;
      }
    }
    return null;
  }

  String? getLastSeenReleaseVersion() {
    if (!_isInitialized) {
      return null;
    }
    final value = appMetaBox.get(_lastSeenReleaseVersionKey)?.trim();
    if (value == null || value.isEmpty) {
      return null;
    }
    return value;
  }

  Future<void> setLastSeenReleaseVersion(String version) async {
    if (!_isInitialized) {
      return;
    }

    final normalized = version.trim();
    if (normalized.isEmpty) {
      return;
    }

    try {
      await appMetaBox.put(_lastSeenReleaseVersionKey, normalized);
    } catch (error, stackTrace) {
      debugPrint(
          'HiveService.setLastSeenReleaseVersion failed: $error\n$stackTrace');
      rethrow;
    }
  }

  List<MessageModel> getMessagesForPeer(String peerId) {
    final normalizedPeerId = _normalizePeerId(peerId);
    final messages = messagesBox.values
        .whereType<MessageModel>()
        .where((m) => _normalizePeerId(m.peerId) == normalizedPeerId)
        .toList(growable: false)
      ..sort(compareMessages);
    return messages;
  }

  List<MessageModel> getMessagesForPeerFromBox(
      Iterable<dynamic> values, String peerId) {
    final normalizedPeerId = _normalizePeerId(peerId);
    final messages = values
        .whereType<MessageModel>()
        .where((m) => _normalizePeerId(m.peerId) == normalizedPeerId)
        .toList(growable: false)
      ..sort(compareMessages);
    return messages;
  }

  int compareMessages(MessageModel a, MessageModel b) {
    final time = timelineTimestamp(a).compareTo(timelineTimestamp(b));
    if (time != 0) return time;
    if (a.isMe != b.isMe) return a.isMe ? 1 : -1;
    final sequence = a.sequence.compareTo(b.sequence);
    return sequence != 0 ? sequence : a.id.compareTo(b.id);
  }

  // New messages track individual reads, including gaps above the viewport.
  // Historical rows use the conversation's existing read timestamp.
  bool isUnread(MessageModel row, int lastRead) =>
      !row.isMe &&
      row.status != 'read' &&
      (row.status == 'received' || timelineTimestamp(row) > lastRead);

  int getUnreadCountForPeer(String peerId) {
    final messages = getMessagesForPeer(peerId);
    if (messages.isEmpty) {
      return 0;
    }

    final lastRead = getLastReadTimestamp(peerId);
    return messages.where((m) => isUnread(m, lastRead)).length;
  }

  String _normalizePeerId(String value) => value.trim().toLowerCase();

  void _registerAdapters() {
    if (!Hive.isAdapterRegistered(1)) {
      Hive.registerAdapter(ContactModelAdapter());
    }
    if (!Hive.isAdapterRegistered(2)) {
      Hive.registerAdapter(MessageModelAdapter());
    }
    if (!Hive.isAdapterRegistered(3)) {
      Hive.registerAdapter(AckStateAdapter());
    }
    if (!Hive.isAdapterRegistered(4)) {
      Hive.registerAdapter(MessageAckAdapter());
    }
  }

  Future<Uint8List> _loadOrCreateEncryptionKey(Directory directory) async {
    final storage = SecureStorageService.instance;
    final existing = await storage.readKey(_keyName);
    if (existing != null) {
      final bytes = base64Decode(existing);
      if (bytes.length != 32) {
        throw const FormatException('Invalid database key');
      }
      return bytes;
    }
    if (storage.profile.isNotEmpty ||
        (await directory.exists() &&
            await directory
                .list(followLinks: false)
                .any((file) => file.path.endsWith('.hive')))) {
      throw StateError(
          'Database key missing. Existing history was left intact.');
    }
    final bytes = Uint8List.fromList(Hive.generateSecureKey());
    await storage.writeKey(_keyName, base64Encode(bytes));
    return bytes;
  }

  Future<void> _migrateQueueRows(Box box) async {
    for (final key in box.keys.toList()) {
      final raw = box.get(key);
      if (raw is Map) continue;
      await _preserve(box, key, raw);
      dynamic decoded;
      if (raw is String) {
        try {
          decoded = jsonDecode(raw);
        } on FormatException {
          // The original is already in encrypted recovery.
        }
      }
      if (decoded is Map) {
        await box.put(key, decoded);
      } else {
        await box.delete(key);
      }
    }
  }

  Future<void> archiveQueueRow(dynamic key, Map raw) async {
    await _preserve(outboundQueueBox, key, raw);
    await outboundQueueBox.delete(key);
  }

  Future<void> _preserve(Box box, dynamic key, dynamic raw) async {
    final entry = {'box': box.name, 'key': key, 'value': raw};
    // Use an independent Hive key. A later import may reuse an old record ID.
    await recoveryBox.add(entry);
    await recoveryBox.flush();
  }

  Future<void> _migrateContactsBoxIfNeeded(Box box) async {
    for (final key in box.keys.toList()) {
      final raw = box.get(key);
      final contact = _parseLegacyContact(raw, key.toString());
      final peer = _normalizePeerId(contact?.peerId ?? '');
      if (raw is ContactModel && key == peer && raw.peerId == peer) continue;
      await _preserve(box, key, raw);
      if (contact != null &&
          peer.isNotEmpty &&
          utf8.encode(peer).length <= 255 &&
          (key == peer || !box.containsKey(peer))) {
        await box.put(
            peer,
            ContactModel(
                peerId: peer,
                publicKeyBase64: contact.publicKeyBase64,
                nickname: contact.nickname,
                lastSeen: contact.lastSeen));
        if (peer == key) continue;
      }
      await box.delete(key);
    }
  }

  Future<void> _migrateMessagesBoxIfNeeded(Box box) async {
    for (final key in box.keys.toList()) {
      final raw = box.get(key);
      final row = _parseLegacyMessage(raw, key.toString());
      if (row == null ||
          row.id.isEmpty ||
          row.id.startsWith('in:') ||
          utf8.encode(row.id).length > 200 ||
          row.peerId.trim().isEmpty) {
        await _preserve(box, key, raw);
        await box.delete(key);
        continue;
      }
      final peer = _normalizePeerId(row.peerId);
      final target = row.isMe ? row.id : inboundKey(peer, row.id);
      if (raw is MessageModel && target == key && row.peerId == peer) continue;
      if (raw is! MessageModel || (target != key && box.containsKey(target))) {
        await _preserve(box, key, raw);
      }
      if (target == key || !box.containsKey(target)) {
        await box.put(
            target,
            MessageModel(
                id: row.id,
                peerId: peer,
                isMe: row.isMe,
                type: row.type,
                content: row.content,
                status: row.status,
                timestamp: row.timestamp,
                sequence: row.sequence));
        if (target == key) continue;
        await box.flush();
      }
      await box.delete(key);
    }
  }

  ContactModel? _parseLegacyContact(dynamic raw, String fallbackKey) {
    try {
      if (raw is ContactModel) {
        return raw;
      }

      Map<String, dynamic>? map;
      if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          map = decoded;
        } else if (decoded is Map) {
          map = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } else if (raw is Map<String, dynamic>) {
        map = raw;
      } else if (raw is Map) {
        map = raw.map((k, v) => MapEntry(k.toString(), v));
      }

      if (map == null) {
        return null;
      }

      final peerId =
          (map['peerId'] ?? map['user_id'] ?? fallbackKey).toString();
      final publicKeyBase64 = (map['publicKeyBase64'] ??
              map['identityKeyB64'] ??
              map['identity_key'] ??
              '')
          .toString();
      final nickname = (map['nickname'] ?? map['name'] ?? 'Contact').toString();
      if (peerId.trim().isEmpty ||
          (publicKeyBase64.isEmpty &&
              !map.containsKey('peerId') &&
              !map.containsKey('user_id'))) {
        return null;
      }
      final lastSeenRaw =
          map['lastSeen'] ?? map['last_seen'] ?? map['updatedAt'];
      final lastSeen = (lastSeenRaw is int)
          ? lastSeenRaw
          : int.tryParse(lastSeenRaw?.toString() ?? '') ??
              DateTime.now().millisecondsSinceEpoch;

      return ContactModel(
        peerId: peerId,
        publicKeyBase64: publicKeyBase64,
        nickname: nickname,
        lastSeen: lastSeen,
      );
    } catch (_) {
      return null;
    }
  }

  MessageModel? _parseLegacyMessage(dynamic raw, String fallbackKey) {
    try {
      if (raw is MessageModel) {
        return raw;
      }

      Map<String, dynamic>? map;
      if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          map = decoded;
        } else if (decoded is Map) {
          map = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } else if (raw is Map<String, dynamic>) {
        map = raw;
      } else if (raw is Map) {
        map = raw.map((k, v) => MapEntry(k.toString(), v));
      }

      if (map == null) {
        return null;
      }

      final id = (map['id'] ?? map['message_id'] ?? fallbackKey).toString();
      final peerId = (map['peerId'] ??
              map['conversationId'] ??
              map['conversation_id'] ??
              map['sender_id'] ??
              '')
          .toString();
      final type = (map['type'] ?? 'text').toString();
      if (id.isEmpty ||
          peerId.isEmpty ||
          !['text', 'image', 'video'].contains(type) ||
          (map['content'] ?? map['decrypted_text'] ?? map['ciphertext_b64']) ==
              null) {
        return null;
      }
      final content = (map['content'] ??
              map['decrypted_text'] ??
              map['ciphertext_b64'] ??
              '')
          .toString();
      final timestampRaw =
          map['timestamp'] ?? map['createdAt'] ?? map['created_at'];
      final timestamp = (timestampRaw is int)
          ? timestampRaw
          : int.tryParse(timestampRaw?.toString() ?? '') ??
              DateTime.now().millisecondsSinceEpoch;
      final isMeRaw = map['isMe'] ?? map['is_me'];
      final isMe = isMeRaw == true ||
          isMeRaw == 1 ||
          isMeRaw?.toString().toLowerCase() == 'true';
      final status = map['status']?.toString();
      final sequence =
          int.tryParse((map['sequence'] ?? map['seq']).toString()) ?? 0;

      return MessageModel(
        id: id,
        peerId: peerId,
        type: type,
        content: content,
        timestamp: timestamp,
        isMe: isMe,
        sequence: sequence < 0 ? 0 : sequence,
        status: ['pending', 'sent', 'failed', 'delivered', 'received', 'read']
                .contains(status)
            ? status!
            : 'sent',
      );
    } catch (_) {
      return null;
    }
  }
}
