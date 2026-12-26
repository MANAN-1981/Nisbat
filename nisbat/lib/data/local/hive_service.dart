import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/utils/display_name.dart';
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
  static const _displayNameKey = 'display_name';
  static const String _lastSeenReleaseVersionKey = 'last_seen_release_version';

  static const schemaVersion = 2;
  static const schemaKey = 'schema_version';
  static const normalizedKey = 'normalized_v2';
  static const _legacyMedia = 'legacy_media_pending';

  static bool validMessageId(String id) =>
      id.isNotEmpty &&
      !id.startsWith('in:') &&
      !id.contains('/') &&
      utf8.encode(id).length <= 200;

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

  Set<String> _mediaPaths() => {
        for (final m in messagesBox.values)
          if (m.type == 'image' || m.type == 'video') m.content,
        for (final item in outboundQueueBox.values)
          if (item['type'] == 'media' && item['content'] is String)
            item['content'] as String,
      };

  Future<void> protectMedia({Set<String>? paths}) async {
    final docs = await getApplicationDocumentsDirectory();
    pendingMediaProtection = 0;
    for (final path in (paths ?? _mediaPaths()).where((p) => p.isNotEmpty)) {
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

  Future<Box<T>> _openRows<T>(String name, HiveCipher cipher,
      Future<void> Function(Box) migrate) async {
    Future<Box<T>> open() =>
        Hive.openBox<T>(name, encryptionCipher: cipher, crashRecovery: false);
    if (appMetaBox.get(normalizedKey) == '1' &&
        appMetaBox.get(schemaKey) == '$schemaVersion') {
      final typed = await open();
      try {
        // Hive casts lazily. A legacy import may have replaced just one box.
        for (final _ in typed.values) {}
        return typed;
      } on TypeError {
        await typed.close();
      }
    }
    await appMetaBox.delete(normalizedKey);
    final raw = await Hive.openBox(name,
        encryptionCipher: cipher, crashRecovery: false);
    try {
      await migrate(raw);
    } finally {
      await raw.close();
    }
    return open();
  }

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

      inboundDedupBox = await Hive.openBox<int>(
        _inboundDedupBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      contactsBox = await _openRows<ContactModel>(
          'contacts', cipher, _migrateContactsBoxIfNeeded);
      messagesBox = await _openRows<MessageModel>(
          'messages', cipher, _migrateMessagesBoxIfNeeded);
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
      outboundQueueBox = await _openRows<Map>(
          _outboundQueueBoxName, cipher, _migrateQueueRows);
      _lastArrival = inboundDedupBox.values.fold<int>(0, max);
      localNicknamesBox = await Hive.openBox<String>(
        _localNicknamesBoxName,
        encryptionCipher: cipher,
        crashRecovery: false,
      );
      final retained = _mediaPaths();
      pendingMediaProtection = 0;
      if (appMetaBox.get(normalizedKey) != '1' ||
          appMetaBox.containsKey(_legacyMedia)) {
        await protectMedia(paths: retained);
        if (pendingMediaProtection == 0) {
          await appMetaBox.delete(_legacyMedia);
        } else {
          await appMetaBox.put(_legacyMedia, '1');
        }
        await appMetaBox.put(normalizedKey, '1');
      }
      for (final record in recoveryBox.values.toList()) {
        dynamic value = record['value'];
        if (value is String) {
          try {
            value = jsonDecode(value);
          } on FormatException {
            // Preserve any standalone archived file reference too.
            retained.add(value as String);
          }
        }
        if (value is MessageModel) retained.add(value.content);
        if (value is Map && value['content'] is String) {
          retained.add(value['content'] as String);
        }
        // A legacy queue copy must not turn quarantined ciphertext back
        // into sendable text. Keep an independent valid message untouched.
        if (record['box'] == 'messages' &&
            value is Map &&
            value['ciphertext_b64'] != null &&
            value['content'] == null &&
            value['decrypted_text'] == null) {
          final id =
              (value['id'] ?? value['message_id'] ?? record['key']).toString();
          if (!validMessageId(id)) continue;
          final previous = messagesBox.get(id);
          final direction = value['isMe'] ?? value['is_me'];
          if (direction != true &&
              direction != 1 &&
              direction?.toString().toLowerCase() != 'true') {
            continue;
          }
          final legacyPeer = value['peerId'] ??
              value['conversationId'] ??
              value['conversation_id'] ??
              value['sender_id'];
          if (legacyPeer == null) continue;
          if (previous != null &&
              previous.isMe &&
              getAck(id, previous.peerId)?.state.isDelivered != true &&
              previous.type == 'text' &&
              previous.peerId == _normalizePeerId(legacyPeer.toString()) &&
              previous.content == value['ciphertext_b64'] &&
              !previous.isDelivered &&
              (previous.status == 'pending' ||
                  previous.status == 'failed' ||
                  outboundQueueBox.containsKey(id))) {
            // Older builds converted the encoded value into a pending chat
            // row. Preserve that version too before disabling its retry.
            await _preserve(messagesBox, id, previous);
            await messagesBox.delete(id);
          }
          if (!messagesBox.containsKey(id)) {
            final queued = outboundQueueBox.get(id);
            if (queued != null &&
                _normalizePeerId(queued['peerId'].toString()) ==
                    _normalizePeerId(legacyPeer.toString()) &&
                queued['type'] == 'text' &&
                (queued['content'] == null ||
                    queued['content'] == value['ciphertext_b64'])) {
              await archiveQueueRow(id, queued);
            }
          }
        }
      }
      await _buildIndex();
      await attachments.recoverManaged(directory, retained);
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
    if (row.receivedAt != null) return row.receivedAt!;
    final key = row.key ?? inboundKey(row.peerId, row.id);
    return inboundDedupBox.get(key) ?? row.timestamp;
  }

  Future<void> saveContact(ContactModel contact) async {
    try {
      final peer = _normalizePeerId(contact.peerId);
      if (peer.isEmpty || utf8.encode(peer).length > 255) {
        throw const FormatException('Invalid contact identity');
      }
      await contactsBox.put(
          peer,
          peer == contact.peerId
              ? contact
              : ContactModel(
                  peerId: peer,
                  publicKeyBase64: contact.publicKeyBase64,
                  lastSeen: contact.lastSeen,
                  displayName: contact.displayName,
                  nickname: contact.nickname));
    } catch (error, stackTrace) {
      debugPrint('HiveService.saveContact failed: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<void> saveMessage(MessageModel message) async {
    try {
      if (!validMessageId(message.id) ||
          message.peerId.trim().isEmpty ||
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
      if (message.type != 'text' &&
          !attachments.isManagedPath(message.content)) {
        await appMetaBox.put(_legacyMedia, '1');
      }
      if (!message.isMe) {
        // Sender clocks and offline delivery cannot determine local unread state.
        _lastArrival = max(DateTime.now().millisecondsSinceEpoch,
            max(_lastArrival, getLastReadTimestamp(message.peerId)) + 1);
        message.receivedAt = _lastArrival;
        // ponytail: preserve rollback ordering until all transfer readers
        // understand field 8, then stop mirroring new arrivals in this box.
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

  String? get displayName => displayNameFrom(appMetaBox.get(_displayNameKey));

  Future<void> saveDisplayName(String value) async {
    final name = displayNameFrom(value);
    if (name == null) throw const FormatException('Invalid display name');
    await appMetaBox.put(_displayNameKey, name);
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
    if (value == null || value.isEmpty) return null;
    // Older nickname dialogs prefilled the generated contact label.
    final alias = value.toLowerCase();
    final prefix =
        normalizedPeerId.substring(0, min(6, normalizedPeerId.length));
    if (alias == normalizedPeerId || alias == 'contact $prefix') {
      return null;
    }
    return value;
  }

  String resolveDisplayNameForPeer(String peerId, {ContactModel? fallback}) =>
      getLocalNickname(peerId) ??
      displayNameFrom((findContactByPeerId(peerId) ?? fallback)?.displayName) ??
      unknownContact;

  ContactModel? findContactByPeerId(String peerId) {
    if (!_isInitialized) {
      return null;
    }
    return contactsBox.get(_normalizePeerId(peerId));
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

  // Rebuildable views only. Hive remains the source of truth.
  final _byPeer = <String, List<MessageModel>>{};
  final _unread = <String, Set<String>>{};
  final _legacyReads = <String, Map<String, MessageModel>>{};
  final outboundSequences = <String, int>{};

  void _indexState(String peer, MessageModel row) {
    if (row.isMe) {
      outboundSequences[peer] = max(outboundSequences[peer] ?? 0, row.sequence);
      return;
    }
    _lastArrival = max(_lastArrival, row.receivedAt ?? 0);
    if (row.status != 'read' && row.status != 'received') {
      (_legacyReads[peer] ??= {})[row.id] = row;
    } else {
      _legacyReads[peer]?.remove(row.id);
    }
    if (isUnread(row, getLastReadTimestamp(peer))) {
      (_unread[peer] ??= {}).add(row.id);
    } else {
      _unread[peer]?.remove(row.id);
    }
  }

  StreamSubscription<BoxEvent>? _indexChanges;
  StreamSubscription<BoxEvent>? _readChanges;

  void _populateIndex() {
    _byPeer.clear();
    _unread.clear();
    _legacyReads.clear();
    outboundSequences.clear();
    for (final row in messagesBox.values) {
      final peer = _normalizePeerId(row.peerId);
      (_byPeer[peer] ??= []).add(row);
      _indexState(peer, row);
    }
    for (final rows in _byPeer.values) {
      rows.sort(compareMessages);
    }
  }

  Future<void> _buildIndex() async {
    await _indexChanges?.cancel();
    await _readChanges?.cancel();
    _populateIndex();
    _indexChanges = messagesBox.watch().listen((event) {
      // Message identity and display order are immutable after insertion.
      if (event.deleted) {
        if (_byPeer.isNotEmpty) _populateIndex();
        return;
      }
      final row = event.value as MessageModel;
      final peer = _normalizePeerId(row.peerId);
      final rows = _byPeer[peer] ??= [];
      var start = 0, end = rows.length;
      while (start < end) {
        final mid = (start + end) ~/ 2;
        if (compareMessages(rows[mid], row) < 0) {
          start = mid + 1;
        } else {
          end = mid;
        }
      }
      if (start < rows.length && compareMessages(rows[start], row) == 0) {
        rows[start] = row;
      } else {
        rows.insert(start, row);
      }
      _indexState(peer, row);
    });
    _readChanges = chatReadBox.watch().listen((event) {
      final peer = event.key.toString();
      final legacy = _legacyReads[peer];
      if (legacy == null) return;
      for (final row in legacy.values) {
        if (isUnread(row, getLastReadTimestamp(peer))) {
          (_unread[peer] ??= {}).add(row.id);
        } else {
          _unread[peer]?.remove(row.id);
        }
      }
    });
  }

  List<MessageModel> getMessagesForPeer(String peerId, {int? limit}) {
    final rows = _byPeer[_normalizePeerId(peerId)];
    if (rows == null) return [];
    return rows.sublist(limit == null ? 0 : max(0, rows.length - limit));
  }

  int messageCountForPeer(String peerId) =>
      _byPeer[_normalizePeerId(peerId)]?.length ?? 0;

  MessageModel? latestForPeer(String peerId) =>
      _byPeer[_normalizePeerId(peerId)]?.lastOrNull;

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

  int getUnreadCountForPeer(String peerId) =>
      _unread[_normalizePeerId(peerId)]?.length ?? 0;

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
                displayName: contact.displayName,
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
      if (row == null || !validMessageId(row.id) || row.peerId.trim().isEmpty) {
        await _preserve(box, key, raw);
        await box.delete(key);
        continue;
      }
      final peer = _normalizePeerId(row.peerId);
      final target = row.isMe ? row.id : inboundKey(peer, row.id);
      final arrival =
          row.receivedAt ?? (row.isMe ? null : inboundDedupBox.get(target));
      if (raw is MessageModel &&
          target == key &&
          row.peerId == peer &&
          arrival == row.receivedAt) {
        continue;
      }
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
                receivedAt: arrival,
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
        displayName: displayNameFrom(map['displayName']),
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
          (map['content'] ?? map['decrypted_text']) is! String) {
        return null;
      }
      final content = (map['content'] ?? map['decrypted_text']) as String;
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
