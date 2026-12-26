import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:mime/mime.dart';

import '../data/local/hive_service.dart';
import '../domain/entities/message_ack.dart';
import '../domain/entities/message_model.dart';

part 'message_queue_manager.g.dart';

enum DeliveryState { created, queued, sent, acked, relayed }

enum MessagePriority { low, normal, high }

@JsonSerializable()
class QueuedMessage {
  const QueuedMessage({
    required this.id,
    required this.peerId,
    required this.type,
    required this.content,
    required this.createdAt,
    required this.updatedAt,
    required this.sequence,
    this.priority = MessagePriority.normal,
    this.state = DeliveryState.created,
    this.retryCount = 0,
    this.maxRetries = 12,
    this.nextAttemptAt,
    this.mimeType,
  });

  final String id;
  final String peerId;
  final String type;
  final String content;
  final int createdAt;
  final int updatedAt;
  final int sequence;
  @JsonKey(fromJson: _priorityFromJson, toJson: _priorityToJson)
  final MessagePriority priority;
  @JsonKey(fromJson: _stateFromJson, toJson: _stateToJson)
  final DeliveryState state;
  final int retryCount;
  final int maxRetries;
  final int? nextAttemptAt;
  final String? mimeType;

  bool get canRetry => retryCount < maxRetries;

  QueuedMessage copyWith({
    String? id,
    String? peerId,
    String? type,
    String? content,
    int? createdAt,
    int? updatedAt,
    int? sequence,
    MessagePriority? priority,
    DeliveryState? state,
    int? retryCount,
    int? maxRetries,
    int? nextAttemptAt,
    String? mimeType,
  }) {
    return QueuedMessage(
      id: id ?? this.id,
      peerId: peerId ?? this.peerId,
      type: type ?? this.type,
      content: content ?? this.content,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      sequence: sequence ?? this.sequence,
      priority: priority ?? this.priority,
      state: state ?? this.state,
      retryCount: retryCount ?? this.retryCount,
      maxRetries: maxRetries ?? this.maxRetries,
      nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
      mimeType: mimeType ?? this.mimeType,
    );
  }

  factory QueuedMessage.fromJson(Map<String, dynamic> json) =>
      _$QueuedMessageFromJson(json);

  Map<String, dynamic> toJson() => _$QueuedMessageToJson(this);
}

MessagePriority _priorityFromJson(dynamic raw) {
  if (raw is num) {
    final index = raw.toInt().clamp(0, MessagePriority.values.length - 1);
    return MessagePriority.values[index];
  }
  if (raw is String) {
    return MessagePriority.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => MessagePriority.normal,
    );
  }
  return MessagePriority.normal;
}

String _priorityToJson(MessagePriority value) => value.name;

DeliveryState _stateFromJson(dynamic raw) {
  if (raw is num) {
    final index = raw.toInt();
    if (index < 0 || index >= DeliveryState.values.length || raw != index) {
      throw const FormatException('Unsupported queue state');
    }
    return DeliveryState.values[index];
  }
  if (raw is String) {
    return DeliveryState.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => throw const FormatException('Unsupported queue state'),
    );
  }
  return DeliveryState.created;
}

String _stateToJson(DeliveryState value) => value.name;

class MessageQueueManager {
  MessageQueueManager(this._hive);

  final HiveService _hive;

  // History is durable before accept(). A failed metadata write must never
  // turn an accepted send back into an editable draft with a new ID.
  final _repairs = <String, (QueuedMessage, String?)>{};

  Future<void> accept(QueuedMessage item, String? myPeerId) async {
    try {
      final row = _hive.messagesBox.get(item.id);
      if (row != null && _matches(item, row) && !row.isDelivered) {
        if (myPeerId != null &&
            myPeerId.isNotEmpty &&
            _hive.getAck(item.id, item.peerId) == null) {
          await _hive.storeAck(MessageAck(
              messageId: item.id,
              fromPeerId: myPeerId,
              toPeerId: item.peerId,
              sentAt: item.createdAt));
        }
        if (!_hive.outboundQueueBox.containsKey(item.id)) await enqueue(item);
      }
      _repairs.remove(item.id);
    } catch (error) {
      _repairs[item.id] = (item, myPeerId);
      debugPrint('Pending delivery metadata will be retried: $error');
    }
  }

  Future<void> retryAccepted() async {
    for (final (item, peer) in _repairs.values.toList()) {
      await accept(item, peer);
    }
  }

  static const maxReadIds = 64;

  static List<String> readIds(String content) {
    if (content.length > 16384) {
      throw const FormatException('Oversized receipt');
    }
    final ids = jsonDecode(content);
    if (ids is! List ||
        ids.isEmpty ||
        ids.length > maxReadIds ||
        ids.any((id) => id is! String || !HiveService.validMessageId(id))) {
      throw const FormatException('Invalid receipt');
    }
    return ids.cast<String>();
  }

  Future<void> recoverPending(String myPeerId) async {
    await retryAccepted();
    final outbox = _hive.outboundQueueBox;
    for (final key in outbox.keys.toList()) {
      final raw = outbox.get(key);
      if (raw == null) continue;
      final item = key is String ? _decode(key, raw) : null;
      var row = key is String ? _hive.messagesBox.get(key) : null;
      if (item == null) {
        // An ambiguous entry must not send another conversation's content.
        await _hive.archiveQueueRow(key, raw);
        continue;
      }
      // Read receipts carry only IDs. Never reconstruct them as chat bubbles.
      if (item.type == 'read') continue;
      if (row == null) {
        // Older media sends wrote the queue before history.
        final mime = item.mimeType ?? lookupMimeType(item.content);
        row = MessageModel(
            id: item.id,
            peerId: item.peerId,
            isMe: true,
            type: item.type == 'text'
                ? 'text'
                : (mime?.startsWith('image/') == true ? 'image' : 'video'),
            content: item.content,
            timestamp: item.createdAt,
            sequence: item.sequence,
            status: item.canRetry ? 'pending' : 'failed');
        await _hive.saveMessage(row);
      }
      if (raw.containsKey('content') || raw['peerId'] != item.peerId) {
        await _put(item);
      }
    }

    for (final message in _hive.messagesBox.values.toList()) {
      if (!message.isMe) continue;
      final item = getById(message.id);
      final ack = _hive.getAck(message.id, message.peerId);
      if (ack?.state.isDelivered == true ||
          message.isDelivered ||
          item?.state == DeliveryState.acked) {
        final read = ack?.state == AckState.read || message.status == 'read';
        final state = read ? AckState.read : AckState.delivered;
        if (item != null ||
            message.status != state.name ||
            (ack != null && ack.state != state)) {
          await acknowledge(message.peerId, message.id, read: read);
        }
        continue;
      }
      // Historical sent rows alone are not evidence of an unfinished send.
      if (item == null &&
          ack == null &&
          message.status != 'pending' &&
          message.status != 'failed') {
        continue;
      }
      if (ack == null) {
        await _hive.storeAck(MessageAck(
            messageId: message.id,
            fromPeerId: myPeerId,
            toPeerId: message.peerId,
            sentAt: message.timestamp,
            state: AckState.pending));
      }
      if (item != null) {
        if (!item.canRetry && message.status != 'failed') {
          message.status = 'failed';
          await message.save();
        }
        continue;
      }
      final media = message.type != 'text';
      await enqueue(QueuedMessage(
        id: message.id,
        peerId: message.peerId,
        type: media ? 'media' : 'text',
        content: message.content,
        createdAt: message.timestamp,
        updatedAt: message.timestamp,
        sequence: message.sequence,
        mimeType: media ? lookupMimeType(message.content) : null,
        priority: media ? MessagePriority.low : MessagePriority.normal,
        retryCount: message.status == 'failed' ? 12 : 0,
      ));
    }
    await retryAccepted();
  }

  bool _matches(QueuedMessage item, MessageModel row) =>
      row.isMe &&
      row.id == item.id &&
      row.peerId == item.peerId &&
      row.content == item.content &&
      (row.type == 'text' ? 'text' : 'media') == item.type;

  Future<void> _put(QueuedMessage item) async {
    final row = _hive.messagesBox.get(item.id);
    if (item.type == 'read') {
      if (row != null ||
          readIds(item.content)
              .any((id) => !_hive.hasReceived(item.peerId, id))) {
        throw StateError('Read receipt requires matching incoming history');
      }
      await _hive.outboundQueueBox.put(item.id, item.toJson());
      return;
    }
    if (row == null || !_matches(item, row)) {
      throw StateError('Queue item requires matching outgoing history');
    }
    if (row.isDelivered && item.state != DeliveryState.acked) {
      return;
    }
    final fields = item.toJson()..remove('content');
    await _hive.outboundQueueBox.put(item.id, fields);
  }

  Future<void> enqueue(QueuedMessage message) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _put(message.copyWith(
        state: DeliveryState.queued, updatedAt: now, nextAttemptAt: now));
  }

  QueuedMessage? getById(String messageId) {
    final raw = _hive.outboundQueueBox.get(messageId);
    if (raw == null) return null;
    return _decode(messageId, raw);
  }

  Map<String, List<QueuedMessage>> pendingByPeer({String? onlyPeer}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final grouped = <String, List<QueuedMessage>>{};
    for (final key in _hive.outboundQueueBox.keys.whereType<String>()) {
      final raw = _hive.outboundQueueBox.get(key)!;
      if (onlyPeer != null && raw['peerId'] != onlyPeer) continue;
      final due = raw['nextAttemptAt'];
      final attempts = raw['retryCount'];
      final limit = raw['maxRetries'];
      if ((due is int && due > now) ||
          (attempts is int && limit is int && attempts >= limit) ||
          raw['state'] == 'acked') {
        continue;
      }
      final item = _decode(key, raw);
      if (item == null ||
          !item.canRetry ||
          item.state == DeliveryState.acked ||
          (item.nextAttemptAt ?? 0) > now) {
        continue;
      }
      (grouped[item.peerId] ??= []).add(item);
    }
    for (final items in grouped.values) {
      items.sort((a, b) {
        final p = b.priority.index.compareTo(a.priority.index);
        if (p != 0) {
          return p;
        }
        final s = a.sequence.compareTo(b.sequence);
        if (s != 0) {
          return s;
        }
        return a.createdAt.compareTo(b.createdAt);
      });
    }
    return grouped;
  }

  Future<List<QueuedMessage>> listPendingForPeer(String peerId) async =>
      pendingByPeer(onlyPeer: peerId)[peerId] ?? [];

  // Read receipts have no chat bubble with a manual retry button. Give them
  // one fresh attempt when a connection for that peer actually succeeds.
  Future<void> reactivateReads(String peerId) async {
    for (final key
        in _hive.outboundQueueBox.keys.whereType<String>().toList()) {
      final raw = _hive.outboundQueueBox.get(key);
      if (raw?['type'] != 'read' || raw?['peerId'] != peerId) continue;
      final item = getById(key);
      if (item != null && !item.canRetry && item.state != DeliveryState.acked) {
        await enqueue(item.copyWith(retryCount: item.maxRetries - 1));
      }
    }
  }

  Future<bool> canSendMedia(String messageId) async {
    final item = getById(messageId);
    if (item == null ||
        item.type != 'media' ||
        !item.canRetry ||
        item.state == DeliveryState.acked ||
        (item.nextAttemptAt ?? 0) > DateTime.now().millisecondsSinceEpoch) {
      return false;
    }
    if (item.state != DeliveryState.sent ||
        item.retryCount + 1 < item.maxRetries) {
      return true;
    }
    await markRetry(messageId, delay: Duration.zero);
    await _hive.updateAckState(messageId, item.peerId, AckState.failed);
    final row = _hive.messagesBox.get(messageId);
    if (row != null && !row.isDelivered) {
      row.status = 'failed';
      await row.save();
    }
    return false;
  }

  Future<void> markSent(String messageId,
      {required Duration ackTimeout, bool relayed = false}) async {
    final msg = getById(messageId);
    if (msg == null) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final repeat = msg.type == 'media' && msg.state == DeliveryState.sent;
    final retries = msg.retryCount + (repeat ? 1 : 0);
    final multiplier = repeat ? 1 << min(3, retries) : 1;
    final nextAttemptAt = now + ackTimeout.inMilliseconds * multiplier;
    final updated = msg.copyWith(
      state: relayed ? DeliveryState.relayed : DeliveryState.sent,
      retryCount: retries,
      updatedAt: now,
      nextAttemptAt: nextAttemptAt,
    );
    await _put(updated);
  }

  Future<void> markRetry(String messageId,
      {required Duration delay, bool offline = false}) async {
    final msg = getById(messageId);
    if (msg == null) {
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = msg.copyWith(
      state: DeliveryState.queued,
      retryCount: offline ? msg.retryCount : msg.retryCount + 1,
      updatedAt: now,
      nextAttemptAt: now + delay.inMilliseconds,
    );

    await _put(updated);
  }

  Future<void> acknowledge(String peerId, String messageId,
      {bool read = false}) async {
    final item = getById(messageId);
    final message = _hive.messagesBox.get(messageId);
    if (item != null && item.peerId != peerId) return;
    if (item?.type == 'read') {
      if (!read) await _hive.outboundQueueBox.delete(messageId);
      return;
    }
    if (message == null || !message.isMe || message.peerId != peerId) return;
    // Commit delivery before deleting the only retry copy.
    final alreadyRead = message.status == 'read' ||
        _hive.getAck(messageId, peerId)?.state == AckState.read;
    final state = read || alreadyRead ? AckState.read : AckState.delivered;
    await _hive.updateAckState(messageId, peerId, state);
    if (message.status != 'read' && message.status != state.name) {
      message.status = state.name;
      await message.save();
    }
    if (item != null) await _hive.outboundQueueBox.delete(messageId);
  }

  Future<void> retryFailed(String peerId, String messageId) async {
    final item = getById(messageId);
    if (item == null || item.peerId != peerId) return;
    await enqueue(item.copyWith(retryCount: 0));
    final message = _hive.messagesBox.get(messageId);
    if (message != null && message.status == 'failed') {
      message.status = 'pending';
      await message.save();
      await _hive.updateAckState(messageId, peerId, AckState.pending);
    }
  }

  bool isInboundDuplicate(String peerId, String messageId) =>
      _hive.hasReceived(peerId, messageId);

  // Version 1 timestamps are retained only until their old expiry.
  Future<void> pruneInboundDedup(
      {Duration maxAge = const Duration(days: 7)}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final toDelete = <dynamic>[];
    for (final key in _hive.inboundDedupBox.keys) {
      if (key is String &&
          key.startsWith('in:') &&
          _hive.messagesBox.containsKey(key)) {
        continue;
      }
      final ts = _hive.inboundDedupBox.get(key) ?? 0;
      if (now - ts > maxAge.inMilliseconds) {
        toDelete.add(key);
      }
    }
    if (toDelete.isNotEmpty) {
      await _hive.inboundDedupBox.deleteAll(toDelete);
    }
  }

  QueuedMessage? _decode(String key, Map raw) {
    try {
      final fields = Map<String, dynamic>.from(raw);
      if (fields['id'] != key ||
          !HiveService.validMessageId(key) ||
          !['media', 'text', 'read'].contains(fields['type'])) {
        return null;
      }
      final peer = (fields['peerId'] as String).trim().toLowerCase();
      if (peer.isEmpty ||
          peer.contains('/') ||
          utf8.encode(peer).length > 255) {
        return null;
      }
      fields['peerId'] = peer;
      final row = _hive.messagesBox.get(key);
      if (fields['type'] == 'read') {
        if (row != null ||
            readIds(fields['content'] as String)
                .any((id) => !_hive.hasReceived(peer, id))) {
          return null;
        }
      }
      fields['content'] ??= row?.content;
      fields['sequence'] ??= row?.sequence ?? 0;
      fields['updatedAt'] ??= fields['createdAt'];
      final item = QueuedMessage.fromJson(fields);
      if (item.retryCount < 0 ||
          item.maxRetries <= 0 ||
          item.sequence < 0 ||
          (row != null && !_matches(item, row))) {
        return null;
      }
      return item;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }
}
