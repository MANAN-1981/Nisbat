import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class SignalingService {
  SignalingService({FirebaseFirestore? firestore})
      : _db = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _db;
  static const Duration _maxOfferAge = Duration(minutes: 2);

  CollectionReference<Map<String, dynamic>> get _rooms =>
      _db.collection('v2_signaling_rooms');
  CollectionReference<Map<String, dynamic>> get _presence =>
      _db.collection('v2_active_chat_presence');
  CollectionReference<Map<String, dynamic>> get _relay =>
      _db.collection('v2_relay_messages');

  Future<String> createOfferRoom({
    required RTCSessionDescription offer,
    required String fromPeerId,
    required String toPeerId,
    required String fromX25519PublicKey,
  }) async {
    final roomRef = _rooms.doc();
    await roomRef.set(<String, dynamic>{
      'fromPeerId': fromPeerId,
      'toPeerId': toPeerId,
      'fromX25519PublicKey': fromX25519PublicKey,
      'offer': <String, dynamic>{
        'sdp': offer.sdp,
        'type': offer.type,
      },
      'connected': false,
      'createdAt': FieldValue.serverTimestamp(),
    });
    return roomRef.id;
  }

  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForIncomingOffers({
    required String myPeerId,
    required FutureOr<void> Function(SignalingOffer) onOffer,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    final handledRoomIds = <String>{};
    late final StreamSubscription<QuerySnapshot<Map<String, dynamic>>> sub;
    sub = _rooms.where('toPeerId', isEqualTo: myPeerId).snapshots().listen(
        (snapshot) async {
      for (final doc in snapshot.docs) {
        if (!handledRoomIds.add(doc.id)) {
          continue;
        }

        final data = doc.data();
        final createdAt = data['createdAt'];
        if (createdAt is Timestamp) {
          final age = DateTime.now().difference(createdAt.toDate());
          if (age > _maxOfferAge) {
            unawaited(deleteRoom(doc.id));
            continue;
          }
        }

        final connected = data['connected'];
        if (connected == true) {
          unawaited(deleteRoom(doc.id));
          continue;
        }

        final offerMap = data['offer'];
        if (offerMap is! Map) {
          continue;
        }

        final sdp = offerMap['sdp']?.toString();
        final type = offerMap['type']?.toString();
        final fromPeerId = data['fromPeerId']?.toString();
        final toPeerId = data['toPeerId']?.toString();
        final fromX25519PublicKey =
            data['fromX25519PublicKey']?.toString() ?? '';
        if (sdp == null ||
            type == null ||
            fromPeerId == null ||
            toPeerId == null ||
            fromX25519PublicKey.isEmpty) {
          continue;
        }

        await onOffer(
          SignalingOffer(
            roomId: doc.id,
            fromPeerId: fromPeerId,
            toPeerId: toPeerId,
            fromX25519PublicKey: fromX25519PublicKey,
            offer: RTCSessionDescription(sdp, type),
          ),
        );
      }
    }, onError: (Object error, StackTrace stackTrace) {
      if (error is FirebaseException &&
          error.code.toLowerCase() == 'permission-denied') {
        unawaited(sub.cancel());
      }
      onError?.call(error, stackTrace);
    });
    return sub;
  }

  Future<void> submitAnswer({
    required String roomId,
    required RTCSessionDescription answer,
    required String answererPeerId,
    required String answererX25519PublicKey,
  }) async {
    try {
      await _rooms.doc(roomId).update(<String, dynamic>{
        'answer': <String, dynamic>{
          'sdp': answer.sdp,
          'type': answer.type,
        },
        'answererPeerId': answererPeerId,
        'answererX25519PublicKey': answererX25519PublicKey,
        'answeredAt': FieldValue.serverTimestamp(),
      });
    } on FirebaseException catch (error) {
      if (_isMissingRoomError(error)) {
        debugPrint('submitAnswer skipped: room already removed room=$roomId');
        return;
      }
      rethrow;
    }
  }

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>> listenForAnswer({
    required String roomId,
    required void Function(SignalingAnswer) onAnswer,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    var emitted = false;
    late final StreamSubscription<DocumentSnapshot<Map<String, dynamic>>> sub;
    sub = _rooms.doc(roomId).snapshots().listen((snapshot) {
      if (emitted || !snapshot.exists) {
        return;
      }
      final data = snapshot.data();
      if (data == null) {
        return;
      }

      final answerMap = data['answer'];
      if (answerMap is! Map) {
        return;
      }

      final sdp = answerMap['sdp']?.toString();
      final type = answerMap['type']?.toString();
      final answererPeerId = data['answererPeerId']?.toString();
      final answererX25519PublicKey =
          data['answererX25519PublicKey']?.toString() ?? '';
      if (sdp == null ||
          type == null ||
          answererPeerId == null ||
          answererX25519PublicKey.isEmpty) {
        return;
      }

      emitted = true;
      onAnswer(
        SignalingAnswer(
          roomId: roomId,
          answererPeerId: answererPeerId,
          answererX25519PublicKey: answererX25519PublicKey,
          answer: RTCSessionDescription(sdp, type),
        ),
      );
    }, onError: (Object error, StackTrace stackTrace) {
      if (error is FirebaseException &&
          error.code.toLowerCase() == 'permission-denied') {
        unawaited(sub.cancel());
      }
      onError?.call(error, stackTrace);
    });
    return sub;
  }

  Future<void> sendIceCandidate({
    required String roomId,
    required String senderPeerId,
    required RTCIceCandidate candidate,
  }) async {
    try {
      await _rooms.doc(roomId).collection('candidates').add(<String, dynamic>{
        'senderPeerId': senderPeerId,
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
        'createdAt': FieldValue.serverTimestamp(),
      });
    } on FirebaseException catch (error) {
      if (_isMissingRoomError(error)) {
        debugPrint(
            'sendIceCandidate skipped: room already removed room=$roomId');
        return;
      }
      rethrow;
    }
  }

  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForIceCandidates({
    required String roomId,
    required String myPeerId,
    required void Function(RTCIceCandidate) onCandidate,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    final seenIds = <String>{};
    late final StreamSubscription<QuerySnapshot<Map<String, dynamic>>> sub;
    sub = _rooms.doc(roomId).collection('candidates').snapshots().listen(
        (snapshot) {
      for (final doc in snapshot.docs) {
        if (!seenIds.add(doc.id)) {
          continue;
        }
        final data = doc.data();
        if (data['senderPeerId']?.toString() == myPeerId) {
          continue;
        }

        final candidate = data['candidate']?.toString();
        final sdpMid = data['sdpMid']?.toString();
        final sdpMLineIndexRaw = data['sdpMLineIndex'];
        final sdpMLineIndex = sdpMLineIndexRaw is int
            ? sdpMLineIndexRaw
            : int.tryParse(sdpMLineIndexRaw?.toString() ?? '');
        if (candidate == null || sdpMid == null || sdpMLineIndex == null) {
          continue;
        }

        onCandidate(RTCIceCandidate(candidate, sdpMid, sdpMLineIndex));
      }
    }, onError: (Object error, StackTrace stackTrace) {
      if (error is FirebaseException &&
          error.code.toLowerCase() == 'permission-denied') {
        unawaited(sub.cancel());
      }
      onError?.call(error, stackTrace);
    });
    return sub;
  }

  Future<void> markConnected({required String roomId}) async {
    try {
      await _rooms.doc(roomId).update(<String, dynamic>{
        'connected': true,
        'connectedAt': FieldValue.serverTimestamp(),
      });
    } on FirebaseException catch (error) {
      if (_isMissingRoomError(error)) {
        debugPrint('markConnected skipped: room already removed room=$roomId');
        return;
      }
      rethrow;
    }
  }

  Future<void> deleteRoom(String roomId) async {
    try {
      final roomRef = _rooms.doc(roomId);
      final candidates = await roomRef.collection('candidates').get();
      if (candidates.docs.isNotEmpty) {
        final batch = _db.batch();
        for (final doc in candidates.docs) {
          batch.delete(doc.reference);
        }
        await batch.commit();
      }
      await roomRef.delete();
      debugPrint('Signaling cleanup complete for room=$roomId');
    } catch (error) {
      debugPrint('Signaling cleanup failed for room=$roomId error=$error');
    }
  }

  // ── Presence with X25519 key ──────────────────────────────────────

  String? _viewing;
  String? _publishedKey;

  Future<void> setActiveChatPeer({
    required String peerId,
    String? activeChatPeerId,
    String? x25519PublicKey,
  }) async {
    final data = <String, dynamic>{
      'peerId': peerId,
      'updatedAt': FieldValue.serverTimestamp(),
      'clientUpdatedAtMs': DateTime.now().millisecondsSinceEpoch,
    };
    if (x25519PublicKey != null && x25519PublicKey.isNotEmpty) {
      data['x25519PublicKey'] = x25519PublicKey;
    }
    final owner = _presence.doc(peerId);
    final batch = _db.batch();
    // Heartbeats only update the private viewing document. Publishing the
    // same key every time would wake every contact's key listener.
    if (_publishedKey != x25519PublicKey || x25519PublicKey == null) {
      batch.set(owner, data);
    }
    final previous = _viewing;
    if (previous != null && previous != activeChatPeerId) {
      batch.delete(owner.collection('viewing').doc(previous));
    }
    if (activeChatPeerId != null && activeChatPeerId.isNotEmpty) {
      batch.set(owner.collection('viewing').doc(activeChatPeerId),
          {'updatedAt': FieldValue.serverTimestamp()});
    }
    _viewing = activeChatPeerId;
    await batch.commit();
    _publishedKey = x25519PublicKey;
  }

  Stream<int?> watchViewing(String peerId, String me) {
    return _presence
        .doc(peerId)
        .collection('viewing')
        .doc(me)
        .snapshots(includeMetadataChanges: true)
        .map((snapshot) {
      if (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
        return null;
      }
      final time = snapshot.data()?['updatedAt'];
      return time is Timestamp ? time.millisecondsSinceEpoch : null;
    });
  }

  Stream<ActiveChatPresence?> watchActiveChatPeer(String peerId) {
    return _presence.doc(peerId).snapshots().map((snapshot) {
      if (!snapshot.exists) {
        return null;
      }
      final data = snapshot.data();
      if (data == null) {
        return null;
      }

      final activeChatPeerId = data['activeChatPeerId']?.toString();
      final updatedAtRaw = data['updatedAt'];
      final updatedAtMs = updatedAtRaw is Timestamp
          ? updatedAtRaw.toDate().millisecondsSinceEpoch
          : 0;
      final clientUpdatedAtRaw = data['clientUpdatedAtMs'];
      final clientUpdatedAtMs = clientUpdatedAtRaw is int
          ? clientUpdatedAtRaw
          : int.tryParse(clientUpdatedAtRaw?.toString() ?? '') ?? 0;
      final x25519PublicKey = data['x25519PublicKey']?.toString();

      return ActiveChatPresence(
        peerId: peerId,
        activeChatPeerId: activeChatPeerId,
        serverUpdatedAtMs: updatedAtMs,
        clientUpdatedAtMs: clientUpdatedAtMs,
        x25519PublicKey: x25519PublicKey,
      );
    });
  }

  // ── Firestore relay for instant text messages ─────────────────────

  /// Write an encrypted text message to Firestore so the receiver gets it
  /// immediately even without a live P2P channel.
  Future<void> writeRelayMessage({
    required String toPeerId,
    required String fromPeerId,
    required String msgId,
    required String type,
    required String encryptedPayload,
    required int sequence,
    required int sentAt,
  }) async {
    await _relay
        .doc(toPeerId)
        .collection('inbox')
        .doc('msg_${fromPeerId}_$msgId')
        .set(<String, dynamic>{
      'fromPeerId': fromPeerId,
      'msgId': msgId,
      'type': type,
      'payload': encryptedPayload,
      'seq': sequence,
      'sentAt': sentAt,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Write a relay ACK so the sender knows the message was received.
  Future<void> writeRelayAck({
    required String toPeerId,
    required String msgId,
    required String fromPeerId,
  }) async {
    await _relay
        .doc(toPeerId)
        .collection('inbox')
        .doc('ack_${fromPeerId}_$msgId')
        .set(<String, dynamic>{
      'fromPeerId': fromPeerId,
      'msgId': msgId,
      'type': 'ack',
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Listen for incoming relay messages (text + ack) addressed to [myPeerId].
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>
      listenForRelayMessages({
    required String myPeerId,
    required FutureOr<void> Function(String docId, Map<String, dynamic> data)
        onMessage,
  }) {
    return _relay
        .doc(myPeerId)
        .collection('inbox')
        .snapshots()
        .listen((snapshot) {
      for (final change in snapshot.docChanges) {
        if (change.type == DocumentChangeType.removed) {
          continue;
        }
        final docId = change.doc.id;
        final data = change.doc.data();
        if (data != null) {
          unawaited(Future.microtask(() => onMessage(docId, data)));
        }
      }
    });
  }

  /// Delete a relay message after processing.
  Future<void> deleteRelayMessage({
    required String myPeerId,
    required String docId,
  }) async {
    try {
      await _relay.doc(myPeerId).collection('inbox').doc(docId).delete();
    } catch (error) {
      debugPrint('[Relay] Delete failed for docId=$docId: $error');
    }
  }

  bool _isMissingRoomError(FirebaseException error) {
    return error.code.toLowerCase() == 'not-found';
  }
}

class ActiveChatPresence {
  const ActiveChatPresence({
    required this.peerId,
    required this.activeChatPeerId,
    required this.serverUpdatedAtMs,
    required this.clientUpdatedAtMs,
    this.x25519PublicKey,
  });

  final String peerId;
  final String? activeChatPeerId;
  final int serverUpdatedAtMs;
  final int clientUpdatedAtMs;
  final String? x25519PublicKey;
}

class SignalingOffer {
  const SignalingOffer({
    required this.roomId,
    required this.fromPeerId,
    required this.toPeerId,
    required this.fromX25519PublicKey,
    required this.offer,
  });

  final String roomId;
  final String fromPeerId;
  final String toPeerId;
  final String fromX25519PublicKey;
  final RTCSessionDescription offer;
}

class SignalingAnswer {
  const SignalingAnswer({
    required this.roomId,
    required this.answererPeerId,
    required this.answererX25519PublicKey,
    required this.answer,
  });

  final String roomId;
  final String answererPeerId;
  final String answererX25519PublicKey;
  final RTCSessionDescription answer;
}
