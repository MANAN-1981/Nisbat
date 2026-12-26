import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../core/utils/display_name.dart';
import 'peer_session.dart';

class SignalingService {
  SignalingService({FirebaseFirestore? firestore})
      : _db = firestore ?? PeerSession.firestore;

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
      for (final change in snapshot.docChanges) {
        final doc = change.doc;
        if (change.type == DocumentChangeType.removed) {
          handledRoomIds.remove(doc.id);
          continue;
        }
        if (!handledRoomIds.add(doc.id)) {
          continue;
        }

        final data = doc.data();
        if (data == null) continue;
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
    if (candidate.candidate == null ||
        (candidate.sdpMid == null && candidate.sdpMLineIndex == null)) {
      return;
    }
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

  static RTCIceCandidate? decodeIceCandidate(Map<String, dynamic> data) {
    final candidate = data['candidate'];
    final mid = data['sdpMid'];
    final rawIndex = data['sdpMLineIndex'];
    final index = rawIndex is int ? rawIndex : int.tryParse('$rawIndex');
    if (candidate is! String ||
        (mid != null && mid is! String) ||
        (index == null && mid == null)) {
      return null;
    }
    return RTCIceCandidate(candidate, mid as String?, index);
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

        final candidate = decodeIceCandidate(data);
        if (candidate != null) onCandidate(candidate);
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
    final roomRef = _rooms.doc(roomId);
    for (var attempt = 0;; attempt++) {
      try {
        // The existing connected flag also closes the room to further ICE.
        await markConnected(roomId: roomId);
        final query = roomRef.collection('candidates').limit(100);
        while (true) {
          final page = await query.get(const GetOptions(source: Source.server));
          if (page.docs.isEmpty) break;
          final batch = _db.batch();
          for (final doc in page.docs) {
            batch.delete(doc.reference);
          }
          await batch.commit();
          if (page.size < 100) break;
        }
        await roomRef.delete();
        return;
      } on FirebaseException catch (error) {
        // Both participants may race to finish cleanup.
        if (_isMissingRoomError(error) || error.code == 'permission-denied') {
          return;
        }
        if (attempt >= 2) {
          debugPrint('Signaling cleanup deferred: ${error.code}');
          return;
        }
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }
  }

  // ── Presence with X25519 key ──────────────────────────────────────

  String? _viewing;
  (String?, String?)? _publishedProfile;
  Future<void> _presenceWrites = Future.value();

  Future<void> setActiveChatPeer({
    required String peerId,
    String? activeChatPeerId,
    String? x25519PublicKey,
    String? displayName,
  }) {
    // Serialize transitions so a failed delete is retried on the next heartbeat.
    final write = _presenceWrites.then((_) async {
      final profile = (x25519PublicKey, displayName);
      if (_publishedProfile == profile &&
          _viewing == null &&
          activeChatPeerId == null) {
        return;
      }
      final data = <String, dynamic>{
        'peerId': peerId,
        'updatedAt': FieldValue.serverTimestamp(),
        'clientUpdatedAtMs': DateTime.now().millisecondsSinceEpoch,
        if (displayName != null) 'displayName': displayName,
      };
      if (x25519PublicKey != null && x25519PublicKey.isNotEmpty) {
        data['x25519PublicKey'] = x25519PublicKey;
      }
      final owner = _presence.doc(peerId);
      final batch = _db.batch();
      // Unchanged profiles should not wake every contact on each heartbeat.
      if (_publishedProfile != profile) {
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
      await batch.commit();
      _viewing = activeChatPeerId;
      _publishedProfile = profile;
    });
    _presenceWrites = write.catchError((Object _) {});
    return write;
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
    return _presence
        .doc(peerId)
        .snapshots(includeMetadataChanges: true)
        // An empty offline cache is not a deletion of the saved contact name.
        .where((snapshot) => snapshot.exists || !snapshot.metadata.isFromCache)
        .map((snapshot) {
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
        displayName: displayNameFrom(data['displayName']),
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
    final inbox = _relay.doc(myPeerId).collection('inbox').orderBy('createdAt');
    const pageSize = 16;
    QueryDocumentSnapshot<Map<String, dynamic>>? cursor;

    Future<void> deliver(
        List<QueryDocumentSnapshot<Map<String, dynamic>>> docs) async {
      for (var i = 0; i < docs.length; i += 4) {
        await Future.wait(docs.skip(i).take(4).map((doc) async {
          await onMessage(doc.id, doc.data());
        }));
      }
      if (docs.isNotEmpty) cursor = docs.last;
    }

    // The live window follows the newest records even if an old message has
    // to wait for a key. Page across the initial backlog and any later gaps
    // in arrival order. Firestore uses the ID to break timestamp ties.
    return inbox
        .limitToLast(pageSize)
        .snapshots(includeMetadataChanges: true)
        .where((snapshot) => !snapshot.metadata.isFromCache)
        .asyncMap((snapshot) async {
      final previous = cursor;
      final window = snapshot.docs;
      final fresh = window.where((doc) {
        if (previous == null) return true;
        final time = (doc.get('createdAt') as Timestamp)
            .compareTo(previous.get('createdAt') as Timestamp);
        return time > 0 || (time == 0 && doc.id.compareTo(previous.id) > 0);
      }).toList();
      if (fresh.length == pageSize) {
        final gap = inbox.endBeforeDocument(fresh.first).limit(pageSize);
        while (true) {
          final last = cursor;
          final page = await (last == null ? gap : gap.startAfterDocument(last))
              .get(const GetOptions(source: Source.server));
          await deliver(page.docs);
          if (page.size < pageSize) break;
        }
      }
      await deliver(fresh);
      return snapshot;
    }).listen(null);
  }

  Future<Map<String, dynamic>?> readRelayMessage({
    required String myPeerId,
    required String docId,
  }) async {
    final doc = await _relay
        .doc(myPeerId)
        .collection('inbox')
        .doc(docId)
        .get(const GetOptions(source: Source.server))
        .timeout(const Duration(seconds: 10));
    return doc.data();
  }

  /// Delete a relay message after processing.
  Future<void> deleteRelayMessage({
    required String myPeerId,
    required String docId,
  }) async {
    await _relay
        .doc(myPeerId)
        .collection('inbox')
        .doc(docId)
        .delete()
        .timeout(const Duration(seconds: 10));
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
    this.displayName,
  });

  final String peerId;
  final String? activeChatPeerId;
  final int serverUpdatedAtMs;
  final int clientUpdatedAtMs;
  final String? x25519PublicKey;
  final String? displayName;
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
