import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../crypto/secure_storage_service.dart';
import '../data/local/hive_service.dart';
import '../data/local/attachment_store.dart';
import '../domain/entities/contact_model.dart';
import '../domain/entities/message_ack.dart';
import '../domain/entities/message_model.dart';
import 'message_queue_manager.dart';
import 'notification_service.dart';
import 'peer_session.dart';
import 'signaling_service.dart';

const bool kRelayOnly = false;
const bool kEnableTurnForTesting =
    bool.fromEnvironment('ENABLE_TURN', defaultValue: false);
const String kTurnUser = String.fromEnvironment('TURN_USER', defaultValue: '');
const String kTurnPass = String.fromEnvironment('TURN_PASS', defaultValue: '');

enum ConnectionStatus { disconnected, connecting, connected, error }

class P2PConnectionException implements Exception {
  P2PConnectionException(this.message);

  final String message;

  @override
  String toString() => message;
}

class P2PService extends ChangeNotifier {
  P2PService(
      {required HiveService hiveService,
      this.session,
      SignalingService? signalingService,
      Future<RTCPeerConnection> Function(Map<String, dynamic>)? peerFactory})
      : _hiveService = hiveService,
        _peerFactory = peerFactory ?? createPeerConnection,
        _signaling = signalingService ?? SignalingService();

  final Future<RTCPeerConnection> Function(Map<String, dynamic>) _peerFactory;

  final HiveService _hiveService;
  final PeerSession? session;
  bool get signedIn => session != null && _initialized && !_disposed;
  Timer? _loginRetry;
  StreamSubscription<({String peer, String? invite})>? _pairedContacts;
  String? _activeInvite;
  String? acceptedInvite;
  Future<void>? _loginInFlight;
  final SignalingService _signaling;
  late final MessageQueueManager _queueManager =
      MessageQueueManager(_hiveService);
  final AesGcm _aes = AesGcm.with256bits();
  final X25519 _x25519 = X25519();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final Uuid _uuid = const Uuid();

  final Map<String, _PeerLink> _links = <String, _PeerLink>{};
  final Map<String, SecretKey> _sessionKeys = <String, SecretKey>{};
  final Map<String, _MediaBuffer> _incomingMediaBuffers =
      <String, _MediaBuffer>{};
  final Map<String, Future<void>> _connectInFlight = <String, Future<void>>{};
  final Map<String, String> _lastErrorByPeer = <String, String>{};
  final Map<String, Timer> _reconnectTimers = <String, Timer>{};
  final Map<String, int> _reconnectAttempts = <String, int>{};
  Timer? _periodicReconnectTimer;
  Timer? _queueFlushTimer;
  String? _activeChatPeerId;
  Future<void>? _presenceWrite;
  final _viewingFrames =
      StreamController<({String peer, bool active})>.broadcast();
  DateTime? _lastCloudHeartbeat;
  static const presenceHeartbeat = Duration(seconds: 4);
  static const presenceLifetime = Duration(seconds: 10);
  final Map<String, int> _outboundSequenceByPeer = <String, int>{};
  final _flushing = <String>{};
  final _flushAgain = <String>{};
  final _relaying = <String>{};
  final _markingRead = <String>{};
  final _pendingRelay = <String, Map<String, dynamic>>{};
  bool _drainingRelay = false;

  void _deferRelay(String id, Map<String, dynamic> data) {
    // Firestore retains unacknowledged envelopes. Keep only routing data
    // for the overflow until a peer key is available.
    _pendingRelay[id] = _pendingRelay.length < 16
        ? data
        : {
            'fromPeerId': data['fromPeerId'],
            'type': data['type'],
            'reload': true,
          };
  }

  Future<void> _drainRelay() async {
    if (_drainingRelay || _disposed || myPeerId == null) return;
    _drainingRelay = true;
    try {
      final ready = _pendingRelay.entries
          .where((entry) {
            final peer = entry.value['fromPeerId'] as String;
            if (_held(peer)) return false;
            _watchPresenceForKey(peer);
            return entry.value['type'] == 'ack' ||
                _sessionKeys.containsKey(peer);
          })
          .take(16)
          .toList();
      for (final entry in ready) {
        if (_disposed || !identical(entry.value, _pendingRelay[entry.key])) {
          continue;
        }
        _pendingRelay.remove(entry.key);
        try {
          final data = entry.value['reload'] == true
              ? await _signaling.readRelayMessage(
                  myPeerId: myPeerId!, docId: entry.key)
              : entry.value;
          if (data != null) await _handleRelayMessage(entry.key, data);
        } catch (_) {
          _pendingRelay[entry.key] = entry.value;
        }
      }
    } finally {
      _drainingRelay = false;
    }
  }

  final _processingRelay = <String>{};
  final _receiving = <String, Future<void>>{};
  final _lastIncomingText = <String, Future<void>>{};
  bool _disposed = false;

  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _incomingOffersSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _relayListenerSub;
  final Map<String, StreamSubscription<ActiveChatPresence?>>
      _presenceKeyWatchers =
      <String, StreamSubscription<ActiveChatPresence?>>{};
  final _pendingDisplayNames = <String, String>{};
  final _confirmedPeers = <String>{};
  final _revoking = <String>{};
  Timer? _removalRetry;

  String _removalKey(String peer) => 'removed:$peer';

  bool _held(String peer) =>
      _hiveService.appMetaBox.containsKey(_removalKey(peer)) ||
      (session != null &&
          SecureStorageService.instance.requiresPairing &&
          !_confirmedPeers.contains(peer));

  bool needsPairing(String peer) => _held(peer);

  Future<void> removeContact(String peer) async {
    // Keep history, read state and queued data together. Persist the intent
    // before deleting locally so startup can finish an interrupted removal.
    await _hiveService.appMetaBox.put(_removalKey(peer), 'pending');
    _confirmedPeers.remove(peer);
    _cancelReconnect(peer);
    _sessionKeys.remove(peer);
    _pendingDisplayNames.remove(peer);
    _pendingRelay.removeWhere((_, item) => item['fromPeerId'] == peer);
    final link = _links[peer];
    if (link != null) {
      await _disposeLink(link);
      _links.remove(peer);
    }
    await _presenceKeyWatchers.remove(peer)?.cancel();
    peerStatus.remove(peer);
    await _hiveService.contactsBox.delete(peer);
    if (_initialized) unawaited(_finishRemoval(peer));
    if (!_disposed) notifyListeners();
  }

  Future<void> _finishRemoval(String peer) async {
    final key = _removalKey(peer);
    if (_disposed ||
        _hiveService.appMetaBox.get(key) != 'pending' ||
        !_revoking.add(peer)) {
      return;
    }
    try {
      await _hiveService.contactsBox.delete(peer);
      await session?.revoke(peer);
      if (!_disposed) await _hiveService.appMetaBox.put(key, 'revoked');
    } catch (_) {
      if (!_disposed) {
        _removalRetry ??= Timer(const Duration(seconds: 30), _resumeRemovals);
      }
    } finally {
      _revoking.remove(peer);
    }
  }

  void _resumeRemovals() {
    _removalRetry = null;
    for (final key
        in _hiveService.appMetaBox.keys.whereType<String>().toList()) {
      if (key.startsWith('removed:')) {
        unawaited(_finishRemoval(key.substring(8)));
      }
    }
  }

  Future<void> joinContact(String peer, String code) async {
    if (_hiveService.appMetaBox.get(_removalKey(peer)) == 'pending') {
      throw StateError('Wait for contact removal to sync.');
    }
    await session!.join(myPeerId!, peer, code);
    await _confirmPairing(peer);
  }

  Future<void> _confirmPairing(String peer) async {
    await _hiveService.appMetaBox.delete(_removalKey(peer));
    _confirmedPeers.add(peer);
    await _queueManager.reactivateReads(peer);
    if (!_disposed) notifyListeners();
  }

  KeyPair? _myX25519KeyPair;
  String? _myX25519PublicKeyBase64;
  bool _initialized = false;
  Future<void>? _initializing;

  final Map<String, ConnectionStatus> peerStatus = <String, ConnectionStatus>{};
  bool isSendingMedia = false;
  double sendProgress = 0;
  String? myPeerId;
  String? get myDisplayName => _hiveService.displayName;

  // Leave room for the encrypted packet header on 64 KiB channels.
  static const int _chunkSize = AttachmentStore.chunkSize;
  static const Duration _ackTimeout = Duration(seconds: 8);
  static const Duration _directTextGrace = Duration(seconds: 2);
  static const Duration _passiveOfferWait = Duration(seconds: 3);
  static const Duration _connectAttemptTimeout = Duration(seconds: 18);
  static const Duration _reconnectLoopInterval = Duration(seconds: 5);

  Future<void> initialize(KeyPair myKeyPair) async {
    if (_initialized || _loginInFlight != null || _loginRetry != null) {
      return;
    }
    if (_initializing != null) {
      return _initializing!;
    }

    _initializing = _initializeInternal(myKeyPair);
    try {
      await _initializing;
    } finally {
      _initializing = null;
    }
  }

  Future<void> _initializeInternal(KeyPair myKeyPair) async {
    try {
      _myX25519KeyPair = await _loadOrCreateX25519KeyPair();
      final x25519PublicKey =
          await _myX25519KeyPair!.extractPublicKey() as SimplePublicKey;
      _myX25519PublicKeyBase64 = base64Encode(x25519PublicKey.bytes);

      _restoreSequences();
      if (session != null) {
        _backgroundLogin();
      } else {
        final public = await myKeyPair.extractPublicKey() as SimplePublicKey;
        myPeerId = await _sha256Hex(public.bytes);
        await _queueManager.recoverPending(myPeerId!);
        _startMessaging();
      }
    } catch (error, stackTrace) {
      debugPrint('P2PService.initialize failed: $error\n$stackTrace');
      rethrow;
    }
  }

  void _backgroundLogin() {
    unawaited(ensureSignedIn().catchError((Object _) {
      if (!_disposed) {
        debugPrint('Peer sign-in unavailable. Retrying in 30 seconds.');
      }
    }));
  }

  Future<void> ensureSignedIn() async {
    if (_disposed || _myX25519PublicKeyBase64 == null || session == null) {
      throw P2PConnectionException(
          'Device identity unavailable. Restart Nisbat.');
    }
    if (_initialized) return;
    final pending = _loginInFlight;
    if (pending != null) return pending;
    _loginRetry?.cancel();
    _loginInFlight = _login();
    try {
      await _loginInFlight;
    } finally {
      _loginInFlight = null;
    }
  }

  Future<void> _login() async {
    try {
      myPeerId = await session!.start();
      if (_disposed) throw StateError('Session closed');
      await _queueManager.recoverPending(myPeerId!);
    } catch (_) {
      if (!_disposed) {
        _loginRetry = Timer(const Duration(seconds: 30), _backgroundLogin);
      }
      rethrow;
    }
    if (_disposed) throw StateError('Session closed');
    _startMessaging();
  }

  Future<String> createPairingCode() async {
    await ensureSignedIn();
    final peer = myPeerId!;
    final invite = await session!.invite(peer);
    _activeInvite = invite;
    return 'NISBAT:2|$peer|$invite';
  }

  void _restoreSequences() {
    _hiveService.outboundSequences.forEach((peer, sequence) {
      _outboundSequenceByPeer[peer] =
          max(_outboundSequenceByPeer[peer] ?? 0, sequence);
    });
  }

  void _startMessaging() {
    _restoreSequences();
    _initialized = true;
    _resumeRemovals();
    _pairedContacts = session?.pairedContacts(myPeerId!).listen((grant) async {
      if (_disposed) return;
      try {
        final removal = _hiveService.appMetaBox.get(_removalKey(grant.peer));
        final fresh = grant.invite != null && grant.invite == _activeInvite;
        if (removal == 'pending' || (removal != null && !fresh)) return;
        if (fresh) {
          await _confirmPairing(grant.peer);
        } else if (_confirmedPeers.add(grant.peer) &&
            SecureStorageService.instance.requiresPairing) {
          notifyListeners();
        }
        final existing = _hiveService.findContactByPeerId(grant.peer);
        if (existing == null) await ensureContact(grant.peer);
        if (_disposed) return;
        // Existing idle contacts refresh their cached profile on demand.
        if (fresh ||
            existing?.displayName == null ||
            _activeChatPeerId == grant.peer) {
          _watchPresenceForKey(grant.peer);
        }
        if (grant.invite != null && grant.invite == _activeInvite) {
          acceptedInvite = grant.invite;
          _activeInvite = null;
          notifyListeners();
        }
      } catch (_) {
        debugPrint('Could not save paired contact.');
      }
    }, onError: (Object _) => debugPrint('Contact sync unavailable.'));
    _incomingOffersSub = _signaling.listenForIncomingOffers(
      myPeerId: myPeerId!,
      onOffer: _handleIncomingOffer,
    );

    _listenToInbox();

    // Publish even before the user opens a conversation.
    unawaited(_publishPresence());
    _startReconnectLoop();
    _startQueueFlushLoop();
    unawaited(_queueManager.pruneInboundDedup());
    unawaited(_hiveService.pruneOldAcks());

    notifyListeners();
  }

  void _listenToInbox() {
    if (_disposed || _relayListenerSub != null) return;
    _relayListenerSub = _signaling.listenForRelayMessages(
      myPeerId: myPeerId!,
      onMessage: _handleRelayMessage,
    )
      ..onError((Object error) {
        debugPrint('Inbox listener stopped: $error');
        unawaited(_relayListenerSub?.cancel());
        _relayListenerSub = null;
      })
      ..onDone(() => _relayListenerSub = null);
  }

  Future<void> connectToPeer(
      String targetPeerId, String remotePublicKeyBase64) async {
    if (_disposed ||
        targetPeerId.isEmpty ||
        targetPeerId == myPeerId ||
        _held(targetPeerId)) {
      return;
    }
    if (!_initialized) {
      throw P2PConnectionException('Waiting for secure sign-in.');
    }

    _watchPresenceForKey(targetPeerId);
    final existing = _links[targetPeerId];
    if (existing != null && _isDataChannelOpen(existing.dataChannel)) {
      _cancelReconnect(targetPeerId);
      _reconnectAttempts[targetPeerId] = 0;
      peerStatus[targetPeerId] = ConnectionStatus.connected;
      notifyListeners();
      return;
    }

    if (!_shouldInitiateOffer(targetPeerId)) {
      peerStatus[targetPeerId] = ConnectionStatus.connecting;
      notifyListeners();
      final connectedByIncoming = await _waitForPeerConnected(
        targetPeerId,
        timeout: _passiveOfferWait,
      );
      if (connectedByIncoming) {
        _cancelReconnect(targetPeerId);
        _reconnectAttempts[targetPeerId] = 0;
        return;
      }
    }

    final pending = _connectInFlight[targetPeerId];
    if (_disposed || _held(targetPeerId)) return;
    if (pending != null) {
      await pending;
      return;
    }

    final op = _connectToPeerInternal(targetPeerId, remotePublicKeyBase64);
    _connectInFlight[targetPeerId] = op;
    try {
      await op;
      if (peerStatus[targetPeerId] != ConnectionStatus.connected) {
        final message = _lastErrorByPeer[targetPeerId] ??
            'Could not establish connection with peer.';
        _scheduleReconnect(targetPeerId,
            remotePublicKeyBase64: remotePublicKeyBase64);
        throw P2PConnectionException(message);
      }
      _cancelReconnect(targetPeerId);
      _reconnectAttempts[targetPeerId] = 0;
      _lastErrorByPeer.remove(targetPeerId);
    } on P2PConnectionException {
      _scheduleReconnect(targetPeerId,
          remotePublicKeyBase64: remotePublicKeyBase64);
      rethrow;
    } catch (error) {
      final message = _describeError(error);
      _setPeerError(targetPeerId, message);
      _scheduleReconnect(targetPeerId,
          remotePublicKeyBase64: remotePublicKeyBase64);
      throw P2PConnectionException(message);
    } finally {
      _connectInFlight.remove(targetPeerId);
      if (peerStatus[targetPeerId] == ConnectionStatus.error) {
        _scheduleReconnect(targetPeerId,
            remotePublicKeyBase64: remotePublicKeyBase64);
      }
    }
  }

  Future<void> _connectToPeerInternal(
      String targetPeerId, String remotePublicKeyBase64) async {
    if (!_initialized || myPeerId == null || _myX25519PublicKeyBase64 == null) {
      throw P2PConnectionException(
          'Local identity is not ready yet. Please retry.');
    }

    peerStatus[targetPeerId] = ConnectionStatus.connecting;
    _lastErrorByPeer.remove(targetPeerId);
    notifyListeners();

    final oldLink = _links[targetPeerId];
    if (oldLink != null) {
      await _disposeLink(oldLink);
    }

    final attempts = kRelayOnly ? <bool>[true, false] : <bool>[false];
    Object? lastError;

    for (var i = 0; i < attempts.length; i++) {
      final relayOnly = attempts[i];
      _PeerLink? attemptedLink;
      try {
        final pc =
            await _peerFactory(_buildRtcConfiguration(relayOnly: relayOnly));
        final dataChannelInit = RTCDataChannelInit()..ordered = true;
        final dataChannel =
            await pc.createDataChannel('nisbat-chat', dataChannelInit);
        if (_disposed || _held(targetPeerId)) {
          await pc.close();
          return;
        }

        final link = _PeerLink(
            peerId: targetPeerId, peerConnection: pc, dataChannel: dataChannel);
        attemptedLink = link;
        _links[targetPeerId] = link;

        _attachPeerConnectionHandlers(link);
        _attachDataChannelHandlers(link, dataChannel);

        final offer = await pc.createOffer();
        await pc.setLocalDescription(offer);

        final roomId = await _signaling
            .createOfferRoom(
              offer: offer,
              fromPeerId: myPeerId!,
              toPeerId: targetPeerId,
              fromX25519PublicKey: _myX25519PublicKeyBase64!,
            )
            .timeout(_connectAttemptTimeout);
        if (!_isLinkActive(targetPeerId, link)) {
          unawaited(_signaling.deleteRoom(roomId));
          return;
        }
        link.roomId = roomId;
        for (final candidate in link.localCandidates) {
          _publishCandidate(link, candidate);
        }
        link.localCandidates.clear();

        link.answerSub = _signaling.listenForAnswer(
          roomId: roomId,
          onAnswer: (answerPayload) async {
            if (answerPayload.answererPeerId != targetPeerId ||
                !_isLinkActive(targetPeerId, link) ||
                link.roomId != roomId) {
              return;
            }
            if (!link.remoteDescriptionApplied) {
              if (_isPeerConnectionInactive(pc)) {
                return;
              }
              try {
                await pc.setRemoteDescription(answerPayload.answer);
              } catch (error, stackTrace) {
                if (_isBenignClosedPeerError(error)) {
                  debugPrint(
                      'Ignoring stale answer for peer=$targetPeerId room=$roomId: $error');
                  return;
                }
                _handleSignalingError(targetPeerId, error, stackTrace);
                return;
              }
              link.remoteDescriptionApplied = true;
              for (final candidate in link.remoteCandidates) {
                await _addCandidate(link, candidate);
              }
              link.remoteCandidates.clear();
            }
            await _deriveAndCacheSessionKey(
                targetPeerId, answerPayload.answererX25519PublicKey);
          },
          onError: (error, stackTrace) {
            _handleSignalingError(targetPeerId, error, stackTrace);
          },
        );

        link.iceSub = _signaling.listenForIceCandidates(
          roomId: roomId,
          myPeerId: myPeerId!,
          onCandidate: (candidate) => _addCandidate(link, candidate),
          onError: (error, stackTrace) {
            _handleSignalingError(targetPeerId, error, stackTrace);
          },
        );

        final connected = await _waitForPeerConnected(targetPeerId,
            timeout: _connectAttemptTimeout);
        if (connected) {
          return;
        }

        final state = pc.connectionState;
        final candidateMode = relayOnly ? 'relay-only' : 'stun+turn';
        lastError = P2PConnectionException(
            'Connection timeout ($candidateMode). Last state: $state');
      } catch (error) {
        lastError = error;
      }

      final currentLink = _links[targetPeerId];
      if (currentLink != null && currentLink != attemptedLink) {
        await _waitForPeerConnected(targetPeerId,
            timeout: _connectAttemptTimeout);
        return;
      }
      if (currentLink != null) {
        await _disposeLink(currentLink);
        _links.remove(targetPeerId);
      }

      await Future<void>.delayed(const Duration(milliseconds: 250));
    }

    final message =
        _describeError(lastError ?? StateError('Unknown connection failure'));
    _setPeerError(targetPeerId, message);
    throw P2PConnectionException(message);
  }

  Future<void> _handleIncomingOffer(SignalingOffer offer) async {
    if (_disposed ||
        _held(offer.fromPeerId) ||
        offer.fromPeerId == myPeerId ||
        offer.toPeerId != myPeerId) {
      return;
    }

    try {
      await _answerOffer(offer).timeout(_connectAttemptTimeout);
    } catch (error) {
      if (_disposed) return;
      final link = _links[offer.fromPeerId];
      if (link != null && link.roomId != offer.roomId) return;
      if (link != null) await _disposeLink(link);
      _setPeerError(offer.fromPeerId, _describeError(error));
      _scheduleReconnect(offer.fromPeerId);
    }
  }

  Future<void> _answerOffer(SignalingOffer offer) async {
    final existing = _links[offer.fromPeerId];
    if (existing != null && _isDataChannelOpen(existing.dataChannel)) {
      await _signaling.deleteRoom(offer.roomId);
      return;
    }

    _cancelReconnect(offer.fromPeerId);

    peerStatus[offer.fromPeerId] = ConnectionStatus.connecting;
    notifyListeners();

    final previousLink = _links[offer.fromPeerId];
    if (previousLink != null) {
      final hasOpenDataChannel = _isDataChannelOpen(previousLink.dataChannel);
      final offerCollision = previousLink.roomId != null && !hasOpenDataChannel;
      final amPolite = (myPeerId ?? '').compareTo(offer.fromPeerId) > 0;
      if (offerCollision && !amPolite) {
        await _signaling.deleteRoom(offer.roomId);
        return;
      }
      await _disposeLink(previousLink);
    }

    final pc = await _peerFactory(_buildRtcConfiguration(relayOnly: false));
    if (_disposed || _held(offer.fromPeerId)) {
      await pc.close();
      return;
    }
    final link = _PeerLink(
        peerId: offer.fromPeerId, peerConnection: pc, roomId: offer.roomId);
    _links[offer.fromPeerId] = link;

    _attachPeerConnectionHandlers(link);

    pc.onDataChannel = (channel) {
      if (!_isLinkActive(link.peerId, link)) return;
      link.dataChannel = channel;
      _attachDataChannelHandlers(link, channel);
    };

    try {
      await pc.setRemoteDescription(offer.offer);
    } catch (error, stackTrace) {
      if (_isBenignClosedPeerError(error)) {
        await _signaling.deleteRoom(offer.roomId);
        return;
      }
      _handleSignalingError(offer.fromPeerId, error, stackTrace);
      await _signaling.deleteRoom(offer.roomId);
      return;
    }
    link.remoteDescriptionApplied = true;
    final answer = await pc.createAnswer();
    await pc.setLocalDescription(answer);

    await _deriveAndCacheSessionKey(
        offer.fromPeerId, offer.fromX25519PublicKey);

    await _signaling.submitAnswer(
      roomId: offer.roomId,
      answer: answer,
      answererPeerId: myPeerId!,
      answererX25519PublicKey: _myX25519PublicKeyBase64!,
    );

    if (!_isLinkActive(link.peerId, link)) return;
    link.iceSub = _signaling.listenForIceCandidates(
      roomId: offer.roomId,
      myPeerId: myPeerId!,
      onCandidate: (candidate) => _addCandidate(link, candidate),
      onError: (error, stackTrace) {
        _handleSignalingError(offer.fromPeerId, error, stackTrace);
      },
    );

    await ensureContact(offer.fromPeerId);
    link.connectionDeadline = Timer(_connectAttemptTimeout, () {
      if (_isLinkActive(link.peerId, link) &&
          !_isDataChannelOpen(link.dataChannel)) {
        _setPeerError(link.peerId, 'Incoming connection timed out.');
        _scheduleReconnect(link.peerId);
      }
    });
  }

  Future<void> sendTextMessage(String targetPeerId, String text,
      [MessagePriority priority = MessagePriority.normal]) async {
    if (_held(targetPeerId)) {
      throw P2PConnectionException('Pair again to send messages.');
    }
    // 900000 Base64 characters, including the nonce and authentication tag.
    if (utf8.encode(text).length > 674972) {
      throw P2PConnectionException(
          'Message too long. Split it into smaller messages.');
    }
    final messageId =
        'msg_${DateTime.now().millisecondsSinceEpoch}_${_uuid.v4()}';
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final sequence = _nextOutboundSequence(targetPeerId);

    // Startup reconciles interrupted writes between history and the queue.
    final msgModel = MessageModel(
      id: messageId,
      peerId: targetPeerId,
      type: 'text',
      content: text,
      timestamp: timestamp,
      isMe: true,
      sequence: sequence,
      status: 'pending',
    );
    await _hiveService.saveMessage(msgModel);

    final myId = myPeerId;
    final wasConnected = _isDataChannelOpen(_links[targetPeerId]?.dataChannel);
    await _queueManager.accept(
      QueuedMessage(
        id: messageId,
        peerId: targetPeerId,
        type: 'text',
        content: text,
        createdAt: timestamp,
        updatedAt: timestamp,
        sequence: sequence,
        priority: priority,
      ),
      myId,
    );

    // Only send offline wakeup if the data channel is NOT already open
    if (!wasConnected && myId != null && myId.isNotEmpty) {
      unawaited(
        _wakePeer(
          recipientPeerId: targetPeerId,
          senderPeerId: myId,
          messageId: messageId,
        ),
      );
    }

    _watchPresenceForKey(targetPeerId);
    unawaited(_flushPeerQueue(targetPeerId));
    if (!wasConnected) {
      unawaited(_ensureConnectedFromContacts(targetPeerId).catchError((_) {}));
    }
  }

  Future<void> sendMedia(String peerId, File file) async {
    if (_held(peerId)) {
      throw P2PConnectionException('Pair again to send attachments.');
    }
    final wasConnected = _isDataChannelOpen(_links[peerId]?.dataChannel);
    final mimeType = lookupMimeType(file.path) ?? 'application/octet-stream';
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final messageId = _uuid.v4();
    final length = await file.length();
    if (length == 0 || length > 16384 * _chunkSize) {
      throw P2PConnectionException('Choose a non-empty file up to 768 MiB.');
    }
    final docs = await getApplicationDocumentsDirectory();
    final extension = _extensionForMime(mimeType);
    final media = await SecureStorageService.instance.mediaDirectory(docs);
    final savedFile = File('${media.path}/$messageId.$extension');
    await _hiveService.attachments.write(savedFile, length, file.openRead());
    final sequence = _nextOutboundSequence(peerId);

    await _hiveService.saveMessage(
      MessageModel(
        id: messageId,
        peerId: peerId,
        type: mimeType.startsWith('image/') ? 'image' : 'video',
        content: savedFile.path,
        timestamp: timestamp,
        isMe: true,
        sequence: sequence,
        status: 'pending',
      ),
    );

    final myId = myPeerId;
    await _queueManager.accept(
      QueuedMessage(
        id: messageId,
        peerId: peerId,
        type: 'media',
        content: savedFile.path,
        createdAt: timestamp,
        updatedAt: timestamp,
        sequence: sequence,
        priority: MessagePriority.low,
        mimeType: mimeType,
      ),
      myId,
    );

    if (!wasConnected && myId != null && myId.isNotEmpty) {
      unawaited(
        _wakePeer(
          recipientPeerId: peerId,
          senderPeerId: myId,
          messageId: messageId,
        ),
      );
    }

    unawaited(_flushPeerQueue(peerId));
    if (!wasConnected) {
      unawaited(_ensureConnectedFromContacts(peerId).catchError((_) {}));
    }
  }

  Future<void> retryMessage(String peerId, String messageId) async {
    await _queueManager.retryFailed(peerId, messageId);
    await _flushPeerQueue(peerId);
  }

  Future<void> markMessagesSeen(String peerId, Iterable<String> ids) async {
    if (_disposed || _activeChatPeerId != peerId || _held(peerId)) return;
    final rows = <String, MessageModel>{};
    for (final id in ids) {
      final key = HiveService.inboundKey(peerId, id);
      final row = _hiveService.messagesBox.get(key);
      if (row == null ||
          row.isMe ||
          row.peerId != peerId ||
          row.status == 'read' ||
          !_markingRead.add(key)) {
        continue;
      }
      rows[key] = row;
      if (rows.length == MessageQueueManager.maxReadIds) break;
    }
    if (rows.isEmpty) return;
    try {
      // Persist the receipt before marking these bubbles seen locally.
      final now = DateTime.now().millisecondsSinceEpoch;
      await _queueManager.enqueue(QueuedMessage(
        id: _uuid.v4(),
        peerId: peerId,
        type: 'read',
        content: jsonEncode(rows.values.map((row) => row.id).toList()),
        createdAt: now,
        updatedAt: now,
        sequence: 0,
        priority: MessagePriority.high,
      ));
      for (final row in rows.values) {
        row.status = 'read';
      }
      await _hiveService.messagesBox.putAll(rows);
      await _hiveService.markChatRead(peerId,
          timestamp:
              rows.values.map(_hiveService.timelineTimestamp).reduce(max));
      _watchPresenceForKey(peerId);
      unawaited(_flushPeerQueue(peerId));
    } catch (error) {
      debugPrint('Could not record visible messages: $error');
    } finally {
      _markingRead.removeAll(rows.keys);
    }
  }

  Future<void> ensureConnected(
      String peerId, String remotePublicKeyBase64) async {
    await connectToPeer(peerId, remotePublicKeyBase64);
  }

  Future<void> _wakePeer(
      {required String recipientPeerId,
      required String senderPeerId,
      required String messageId}) async {
    if (!NotificationService.pushWakeups) return;
    await session?.ready;
    if (_disposed ||
        _held(recipientPeerId) ||
        _queueManager.getById(messageId) == null) {
      return;
    }
    await NotificationService.instance.enqueueOfflineWakeup(
        recipientPeerId: recipientPeerId,
        senderPeerId: senderPeerId,
        messageId: messageId);
  }

  String? getLastError(String peerId) => _lastErrorByPeer[peerId];

  Future<void> setActiveChatPeer(String peerId) async {
    if (_disposed || peerId.isEmpty || peerId == myPeerId || _held(peerId)) {
      return;
    }
    if (_activeChatPeerId == peerId) {
      final link = _links[peerId];
      if (link != null && _isDataChannelOpen(link.dataChannel)) {
        try {
          await link.dataChannel!
              .send(RTCDataChannelMessage('{"type":"viewing","active":true}'))
              .timeout(_directTextGrace);
          // Older clients ignore the frame. Keep the cloud fallback until
          // this channel has actually confirmed a recent heartbeat.
          final ack = link.viewingAck;
          if (ack != null &&
              DateTime.now().difference(ack) < presenceLifetime) {
            return;
          }
        } catch (_) {
          // Continue with cloud presence on a stalled channel.
        }
      }
      if (_disposed || _activeChatPeerId != peerId || _presenceWrite != null) {
        return;
      }
      final last = _lastCloudHeartbeat;
      if (last != null &&
          DateTime.now().difference(last) < const Duration(seconds: 7)) {
        return;
      }
    }
    NotificationService.instance.visibleChat = peerId;
    _activeChatPeerId = peerId;
    _lastCloudHeartbeat = DateTime.now();
    await _publishPresence();
  }

  Future<void> clearActiveChatPeer({String? expectedPeerId}) async {
    if (expectedPeerId != null &&
        _normalizePeerId(_activeChatPeerId ?? '') !=
            _normalizePeerId(expectedPeerId)) {
      return;
    }
    if (_activeChatPeerId == null) {
      return;
    }
    NotificationService.instance.visibleChat = null;
    final link = _links[_activeChatPeerId];
    _activeChatPeerId = null;
    if (link?.viewingAck != null && _isDataChannelOpen(link?.dataChannel)) {
      unawaited(link!.dataChannel!
          .send(RTCDataChannelMessage('{"type":"viewing","active":false}'))
          .catchError((Object _) {}));
    }
    await _publishPresence();
  }

  Future<void> saveDisplayName(String value) async {
    await _hiveService.saveDisplayName(value);
    // Sign-in republishes the saved profile if setup finished offline.
    unawaited(_publishPresence());
  }

  Future<void> _publishPresence() async {
    if (!_initialized || _disposed) return;
    final write = _signaling.setActiveChatPeer(
      peerId: myPeerId!,
      activeChatPeerId: _activeChatPeerId,
      x25519PublicKey: _myX25519PublicKeyBase64,
      displayName: myDisplayName,
    );
    _presenceWrite = write;
    try {
      await write;
    } catch (error) {
      debugPrint('Presence unavailable: $error');
    } finally {
      if (identical(_presenceWrite, write)) _presenceWrite = null;
    }
  }

  Stream<bool> watchPeerViewingMyChat(String peerId) async* {
    final me = await session?.ready ?? myPeerId;
    if (me == null || me.isEmpty || _held(peerId)) {
      yield false;
      return;
    }

    yield* Stream<bool>.multi((events) {
      Timer? expiry;
      Timer? retry;
      StreamSubscription<int?>? subscription;
      int? previous;
      Timer? directExpiry;
      final direct = _viewingFrames.stream.listen((frame) {
        if (frame.peer != peerId) return;
        expiry?.cancel();
        directExpiry?.cancel();
        events.add(frame.active);
        directExpiry = Timer(presenceLifetime, () => events.add(false));
      });
      void listen() {
        subscription = _signaling.watchViewing(peerId, me).listen((updatedAt) {
          if (directExpiry?.isActive == true) return;
          expiry?.cancel();
          if (updatedAt == null) {
            previous = null;
            events.add(false);
            return;
          }
          // Check the first server snapshot for stale data. Subsequent live
          // heartbeats can be timed locally even if the phone clock is skewed.
          final advanced = previous != null && updatedAt > previous!;
          previous = updatedAt;
          final age =
              advanced ? 0 : DateTime.now().millisecondsSinceEpoch - updatedAt;
          final remaining = presenceLifetime.inMilliseconds - max<int>(0, age);
          if (age < -2000 || remaining <= 0) {
            events.add(false);
            return;
          }
          events.add(true);
          // A phone losing its network cannot delete the viewing document.
          expiry =
              Timer(Duration(milliseconds: remaining), () => events.add(false));
        }, onError: (Object _) {
          expiry?.cancel();
          previous = null;
          if (directExpiry?.isActive != true) events.add(false);
          retry = Timer(presenceHeartbeat, listen);
        }, cancelOnError: true);
      }

      listen();
      events.onCancel = () {
        expiry?.cancel();
        directExpiry?.cancel();
        unawaited(direct.cancel());
        retry?.cancel();
        return subscription?.cancel();
      };
    }).distinct();
  }

  // ── Presence-based session key derivation ─────────────────────────

  void _watchPresenceForKey(String peerId) {
    if (!_initialized || _disposed || _held(peerId)) return;
    if (peerId.isEmpty ||
        peerId == myPeerId ||
        _presenceKeyWatchers.containsKey(peerId)) {
      return;
    }
    _presenceKeyWatchers[peerId] =
        _signaling.watchActiveChatPeer(peerId).listen((presence) {
      if (_disposed) return;
      unawaited(_cacheDisplayName(peerId, presence?.displayName).catchError(
          (Object _) => debugPrint('Could not save contact name.')));
      final key = presence?.x25519PublicKey;
      if (key != null && key.isNotEmpty && !_sessionKeys.containsKey(peerId)) {
        unawaited(
            _deriveAndCacheSessionKey(peerId, key).catchError((Object error) {
          debugPrint('Invalid peer presence key: $error');
        }));
      }
    }, onError: (Object error) {
      unawaited(_presenceKeyWatchers.remove(peerId)?.cancel());
      debugPrint('Presence listener failed: $error');
    });
  }

  Future<void> _handleRelayMessage(
      String docId, Map<String, dynamic> data) async {
    final me = myPeerId;
    final peer = data['fromPeerId'];
    final id = data['msgId'];
    if (_disposed ||
        me == null ||
        peer is! String ||
        peer.isEmpty ||
        peer == me ||
        id is! String ||
        !HiveService.validMessageId(id) ||
        peer.contains('/')) {
      return;
    }
    if (!_processingRelay.add(docId)) return;
    _pendingRelay.remove(docId);
    try {
      if (_held(peer)) {
        if (!_hiveService.appMetaBox.containsKey(_removalKey(peer))) {
          _deferRelay(docId, data);
        }
        return;
      }
      if (data['type'] == 'ack' &&
          (docId == 'ack_$id' || docId == 'ack_${peer}_$id')) {
        await _queueManager.acknowledge(peer, id);
      } else if (data['type'] == 'text' &&
          (docId == id || docId == 'msg_${peer}_$id')) {
        _watchPresenceForKey(peer);
        await _receiving[HiveService.inboundKey(peer, id)];
        if (!_queueManager.isInboundDuplicate(peer, id)) {
          final key = _sessionKeys[peer];
          if (key == null) {
            _deferRelay(docId, data);
            return;
          }
          await _receiveText(peer, data, key);
        }
        await _signaling
            .writeRelayAck(toPeerId: peer, msgId: id, fromPeerId: me)
            .timeout(_ackTimeout);
      } else {
        return;
      }
      await _signaling.deleteRelayMessage(myPeerId: me, docId: docId);
    } catch (error) {
      // Preserve the remote copy until durable storage and the ACK both succeed.
      if (error is TimeoutException ||
          error is IOException ||
          (error is FirebaseException && error.code != 'permission-denied')) {
        _deferRelay(docId, data);
      }
      debugPrint('Relay processing failed: $error');
    } finally {
      _processingRelay.remove(docId);
    }
  }

  Future<void> _receiveText(
      String peer, Map<String, dynamic> data, SecretKey key) async {
    final id = data['msgId'] as String;
    final identity = HiveService.inboundKey(peer, id);
    final pending = _receiving[identity];
    if (pending != null) return pending;
    // A reconnect can release a whole inbox at once. Serialize storage per
    // sender, without making later messages wait for a network ACK.
    final previous = _lastIncomingText[peer] ?? Future<void>.value();
    final operation = previous
        .catchError((Object _) {})
        .then((_) => _decryptAndStore(peer, id, data, key));
    _receiving[identity] = operation;
    _lastIncomingText[peer] = operation;
    try {
      await operation;
    } finally {
      _receiving.remove(identity);
      if (identical(_lastIncomingText[peer], operation)) {
        _lastIncomingText.remove(peer);
      }
    }
  }

  Future<void> _decryptAndStore(
      String peer, String id, Map<String, dynamic> data, SecretKey key) async {
    if (_hiveService.hasReceived(peer, id)) return;
    final decrypted =
        await _decryptBytes(base64Decode(data['payload'] as String), key);
    // An authenticated 0xff prefix cannot start UTF-8 chat text. Both
    // transports use the same encrypted frame and delivery ACK for a read batch.
    if (decrypted.isNotEmpty && decrypted.first == 0xff) {
      if (data['seq'] != 0 || decrypted.length > 16385) {
        throw const FormatException('Invalid read frame');
      }
      final ids =
          MessageQueueManager.readIds(utf8.decode(decrypted.sublist(1)));
      for (final target in ids) {
        await _queueManager.acknowledge(peer, target, read: true);
      }
      return;
    }
    final text = utf8.decode(decrypted);
    final storagePeerId = _normalizePeerId(peer);
    await ensureContact(storagePeerId);
    await _storeInboundText(
      peerId: storagePeerId,
      messageId: id,
      sequence: (data['seq'] as num?)?.toInt() ?? 0,
      sentAt: (data['sentAt'] as num?)?.toInt() ?? 0,
      text: text,
    );
  }

  Future<void> _ensureConnectedFromContacts(String peerId) async {
    final existing = _links[peerId];
    if (existing != null && _isDataChannelOpen(existing.dataChannel)) {
      return;
    }

    final contact = _hiveService.contactsBox.get(peerId);
    if (contact == null) {
      throw P2PConnectionException(
          'Contact not found locally. Please scan QR again.');
    }

    await connectToPeer(peerId, contact.publicKeyBase64);
  }

  void _publishCandidate(_PeerLink link, RTCIceCandidate candidate) {
    if (!_isLinkActive(link.peerId, link) || candidate.candidate == null) {
      return;
    }
    if (link.roomId == null) {
      if (!_isDataChannelOpen(link.dataChannel)) {
        link.localCandidates.add(candidate);
      }
      return;
    }
    unawaited(_signaling
        .sendIceCandidate(
          roomId: link.roomId!,
          senderPeerId: myPeerId!,
          candidate: candidate,
        )
        .catchError(
            (Object error) => debugPrint('ICE publication failed: $error')));
  }

  Future<void> _addCandidate(_PeerLink link, RTCIceCandidate candidate) async {
    if (!_isLinkActive(link.peerId, link) || link.roomId == null) return;
    if (!link.remoteDescriptionApplied) {
      link.remoteCandidates.add(candidate);
      return;
    }
    try {
      await link.peerConnection.addCandidate(candidate);
    } catch (error) {
      if (_isLinkActive(link.peerId, link)) {
        debugPrint('ICE candidate rejected: $error');
      }
    }
  }

  void _attachPeerConnectionHandlers(_PeerLink link) {
    final pc = link.peerConnection;
    pc.onIceCandidate = (candidate) => _publishCandidate(link, candidate);

    pc.onConnectionState = (state) {
      if (!_isLinkActive(link.peerId, link)) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected &&
          _isDataChannelOpen(link.dataChannel)) {
        _cancelReconnect(link.peerId);
        peerStatus[link.peerId] = ConnectionStatus.connected;
        _lastErrorByPeer.remove(link.peerId);
        notifyListeners();
        return;
      }
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _setPeerError(link.peerId, 'Peer connection failed ($state).');
        debugPrint(
            'Peer connection failed for peer=${link.peerId} state=$state');
        _scheduleReconnect(link.peerId);
        return;
      }
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        peerStatus[link.peerId] = ConnectionStatus.connecting;
        _lastErrorByPeer[link.peerId] = 'Connection unstable, retrying...';
        _scheduleReconnect(link.peerId, immediate: false);
        notifyListeners();
      }
    };

    pc.onIceConnectionState = (state) {
      if (!_isLinkActive(link.peerId, link)) return;
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateFailed ||
          state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
        if (!_isDataChannelOpen(link.dataChannel)) {
          if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
            _setPeerError(link.peerId, 'ICE negotiation failed.');
            _scheduleReconnect(link.peerId);
          } else {
            peerStatus[link.peerId] = ConnectionStatus.disconnected;
            _lastErrorByPeer.putIfAbsent(
                link.peerId, () => 'Peer disconnected.');
            _scheduleReconnect(link.peerId);
            notifyListeners();
          }
        }
      }
    };
  }

  void _attachDataChannelHandlers(_PeerLink link, RTCDataChannel channel) {
    channel.onDataChannelState = (state) {
      if (!_isLinkActive(link.peerId, link)) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        link.connectionDeadline?.cancel();
        peerStatus[link.peerId] = ConnectionStatus.connected;
        _lastErrorByPeer.remove(link.peerId);
        _cancelReconnect(link.peerId);
        _reconnectAttempts[link.peerId] = 0;
        notifyListeners();
        _cleanupSignalingRoom(link);
        unawaited(_resumePeer(link.peerId));
      } else if (state == RTCDataChannelState.RTCDataChannelClosing ||
          state == RTCDataChannelState.RTCDataChannelClosed) {
        peerStatus[link.peerId] = ConnectionStatus.disconnected;
        _lastErrorByPeer.putIfAbsent(link.peerId, () => 'Data channel closed.');
        _scheduleReconnect(link.peerId);
        notifyListeners();
      }
    };

    channel.onMessage = (message) {
      // An ordered channel still invokes callbacks before prior async work ends.
      final size =
          message.isBinary ? message.binary.length : message.text.length;
      // Oversubscribed media is retried without acknowledging partial files.
      if (message.isBinary && link.queuedBytes + size > 8 * 1024 * 1024) return;
      link.queuedBytes += size;
      link.incoming = link.incoming.then((_) async {
        if (!_isLinkActive(link.peerId, link)) return;
        if (message.isBinary) {
          await _handleIncomingBinary(link.peerId, message.binary);
        } else {
          await _routeIncomingData(link.peerId, message.text);
        }
      }).catchError((Object error) {
        debugPrint('Incoming frame rejected: $error');
      }).whenComplete(() {
        link.queuedBytes -= size;
      });
    };
  }

  Future<void> _resumePeer(String peer) async {
    if (_disposed || _held(peer)) return;
    try {
      await _queueManager.reactivateReads(peer);
      await _flushPeerQueue(peer);
    } catch (error) {
      debugPrint('Could not resume queued receipts: $error');
    }
  }

  Future<void> _routeIncomingData(String peerId, String textData) async {
    Map<String, dynamic>? data;
    try {
      final decoded = jsonDecode(textData);
      if (decoded is Map) {
        data = decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      return;
    }
    if (data == null) {
      return;
    }

    final type = data['type']?.toString();
    if (type == null) {
      return;
    }

    switch (type) {
      case 'viewing':
        final active = data['active'];
        if (active is! bool) return;
        _viewingFrames.add((peer: peerId, active: active));
        final channel = _links[peerId]?.dataChannel;
        if (active && _isDataChannelOpen(channel)) {
          await channel!.send(RTCDataChannelMessage('{"type":"viewing_ack"}'));
        }
        break;
      case 'viewing_ack':
        _links[peerId]?.viewingAck = DateTime.now();
        break;
      case 'ack':
        final msgId = data['msgId'];
        if (msgId is! String || !HiveService.validMessageId(msgId)) return;
        await _queueManager.acknowledge(peerId, msgId);
        break;
      case 'text':
        final msgId = data['msgId'];
        if (msgId is! String || !HiveService.validMessageId(msgId)) {
          return;
        }
        await _receiving[HiveService.inboundKey(peerId, msgId)];
        if (!_queueManager.isInboundDuplicate(peerId, msgId)) {
          final key = await _waitForSessionKey(peerId);
          if (key == null) return;
          await _receiveText(peerId, data, key);
        }
        await _sendAck(peerId, msgId);
        break;
      case 'media_start':
        final fileId = data['fileId']?.toString() ?? _uuid.v4();
        final msgId = data['msgId']?.toString() ?? fileId;
        final seq = (data['seq'] as num?)?.toInt() ?? 0;
        final sentAt = (data['sentAt'] as num?)?.toInt() ?? 0;
        final mimeType = data['mime']?.toString() ?? 'application/octet-stream';
        final totalChunks = (data['totalChunks'] as num?)?.toInt() ?? 0;
        await _incomingMediaBuffers.remove(peerId)?.discard();
        if (fileId.isEmpty ||
            !HiveService.validMessageId(msgId) ||
            totalChunks <= 0 ||
            totalChunks > 16384) {
          return;
        }
        if (_queueManager.isInboundDuplicate(peerId, msgId)) {
          await _sendAck(peerId, msgId);
          return;
        }
        final directory = await SecureStorageService.instance
            .mediaDirectory(await getApplicationDocumentsDirectory());
        final staged = File('${directory.path}/${_uuid.v4()}.part');
        _incomingMediaBuffers[peerId] = _MediaBuffer(
          staged: staged,
          file: await staged.open(mode: FileMode.write),
          fileId: fileId,
          messageId: msgId,
          sequence: seq,
          sentAt: sentAt,
          mimeType: mimeType,
          totalChunks: totalChunks,
        );
        break;
      case 'media_end':
        final fileId = data['fileId']?.toString();
        if (fileId == null) {
          return;
        }
        await _flushMediaBuffer(peerId, fileId);
        break;
      default:
        break;
    }
  }

  Future<void> _handleIncomingBinary(String peerId, Uint8List binary) async {
    if (binary.length <= 4) {
      return;
    }
    final buffer = _incomingMediaBuffers[peerId];
    if (buffer == null || binary.length <= 32 || binary.length > 65536 + 32) {
      return;
    }
    final index = ByteData.sublistView(binary).getUint32(0, Endian.big);
    if (index >= buffer.totalChunks || buffer.chunks.containsKey(index)) return;
    // Retain the encrypted wire frames on disk. The legacy media_start
    // frame gives a chunk count but no final byte count for the file header.
    final size = binary.length - 4;
    if (buffer.length + size - 28 > 16384 * _chunkSize) return;
    final offset = await buffer.file.position();
    await buffer.file.writeFrom(binary, 4);
    buffer.chunks[index] = (offset, size);
    buffer.length += size - 28;
  }

  Future<void> _flushMediaBuffer(String peerId, String fileId) async {
    final buffer = _incomingMediaBuffers[peerId];
    if (buffer == null || buffer.fileId != fileId) return;
    _incomingMediaBuffers.remove(peerId);
    try {
      if (_queueManager.isInboundDuplicate(peerId, buffer.messageId)) {
        await _sendAck(peerId, buffer.messageId);
        return;
      }
      if (buffer.chunks.length != buffer.totalChunks) return;

      final key = await _waitForSessionKey(peerId);
      if (key == null || _disposed || _held(peerId)) return;
      final extension = _extensionForMime(buffer.mimeType);
      final output =
          File('${buffer.staged.parent.path}/${_uuid.v4()}.$extension');
      Stream<Uint8List> frames() async* {
        for (var i = 0; i < buffer.totalChunks; i++) {
          if (_disposed || _held(peerId)) {
            throw StateError('Transfer cancelled');
          }
          final (offset, size) = buffer.chunks[i]!;
          await buffer.file.setPosition(offset);
          final frame = await buffer.file.read(size);
          if (frame.length != size) {
            throw const FormatException('Truncated media');
          }
          yield await _decryptBytes(frame, key);
        }
      }

      await _hiveService.attachments.write(output, buffer.length, frames());

      final storagePeerId = _normalizePeerId(peerId);
      await ensureContact(storagePeerId);
      await _storeInboundMedia(
        peerId: peerId,
        media: _InboundOrderedMedia(
          messageId: buffer.messageId,
          sequence: buffer.sequence,
          sentAt: buffer.sentAt,
          mimeType: buffer.mimeType,
          outputPath: output.path,
          storagePeerId: storagePeerId,
        ),
      );
      await _sendAck(peerId, buffer.messageId);
      notifyListeners();
    } finally {
      await buffer.discard();
    }
  }

  Future<void> _storeInboundMedia({
    required String peerId,
    required _InboundOrderedMedia media,
  }) async {
    if (_queueManager.isInboundDuplicate(peerId, media.messageId)) {
      return;
    }

    final storagePeerId = media.storagePeerId;
    final storedTimestamp = _inboundTimestamp(media.sentAt);

    await _hiveService.saveMessage(
      MessageModel(
        id: media.messageId,
        peerId: storagePeerId,
        type: media.mimeType.startsWith('image/') ? 'image' : 'video',
        content: media.outputPath,
        timestamp: storedTimestamp,
        isMe: false,
        status: 'received',
        sequence: media.sequence,
      ),
    );

    unawaited(NotificationService.instance
        .showDirectMessageNotification(
          peerId: storagePeerId,
          body: media.mimeType.startsWith('image/') ? 'Photo' : 'Video',
          messageId: media.messageId,
        )
        .catchError(
            (Object error) => debugPrint('Media notification failed: $error')));
  }

  int _inboundTimestamp(int sentAt) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return sentAt > 0 && sentAt <= now ? sentAt : now;
  }

  Future<void> _deriveAndCacheSessionKey(
      String peerId, String remoteX25519PublicKeyBase64) async {
    if (_sessionKeys.containsKey(peerId)) {
      return;
    }

    final remotePublicKey = SimplePublicKey(
      base64Decode(remoteX25519PublicKeyBase64),
      type: KeyPairType.x25519,
    );

    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: _myX25519KeyPair!,
      remotePublicKey: remotePublicKey,
    );

    final aesKey = await _hkdf.deriveKey(
      secretKey: sharedSecret,
      info: utf8.encode('nisbat-v1-aes-key'),
    );

    if (_disposed || _held(peerId)) return;
    _sessionKeys[peerId] = aesKey;
    unawaited(_drainRelay());
    unawaited(_flushPeerQueue(peerId));
  }

  Future<SecretKey?> _waitForSessionKey(String peerId,
      {Duration timeout = const Duration(seconds: 4)}) async {
    final existing = _sessionKeys[peerId];
    if (existing != null) {
      return existing;
    }

    final started = DateTime.now();
    while (DateTime.now().difference(started) < timeout) {
      final key = _sessionKeys[peerId];
      if (key != null) {
        return key;
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    return _sessionKeys[peerId];
  }

  Future<bool> _waitForPeerConnected(String peerId,
      {Duration timeout = const Duration(seconds: 10)}) async {
    final start = DateTime.now();
    while (DateTime.now().difference(start) < timeout) {
      if (peerStatus[peerId] == ConnectionStatus.connected) {
        return true;
      }
      if (peerStatus[peerId] == ConnectionStatus.error) {
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return peerStatus[peerId] == ConnectionStatus.connected;
  }

  int _nextOutboundSequence(String peerId) {
    final next = (_outboundSequenceByPeer[peerId] ?? 0) + 1;
    _outboundSequenceByPeer[peerId] = next;
    return next;
  }

  void _startQueueFlushLoop() {
    _queueFlushTimer?.cancel();
    _queueFlushTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_flushConnectedQueues().catchError((Object error) {
        debugPrint('Queue poll failed: $error');
      }));
    });
  }

  Future<void> _flushConnectedQueues() async {
    _listenToInbox();
    unawaited(_drainRelay());
    await _queueManager.retryAccepted();
    if (_disposed) return;
    for (final entry in _queueManager.pendingByPeer().entries) {
      if (_held(entry.key)) continue;
      _watchPresenceForKey(entry.key);
      unawaited(_flushPeerQueue(entry.key, entry.value));
    }
  }

  Future<void> _flushPeerQueue(String peerId,
      [List<QueuedMessage>? due]) async {
    final key = _sessionKeys[peerId];
    if (_disposed || key == null || _held(peerId)) return;
    if (!_flushing.add(peerId)) {
      _flushAgain.add(peerId);
      return;
    }
    try {
      final pending = due ?? await _queueManager.listPendingForPeer(peerId);
      for (final item in pending) {
        if (_disposed || _held(peerId)) return;
        if (_relaying.contains(item.id) ||
            !_hiveService.outboundQueueBox.containsKey(item.id)) {
          continue;
        }
        final channel = _links[peerId]?.dataChannel;
        final direct = peerStatus[peerId] == ConnectionStatus.connected &&
            _isDataChannelOpen(channel);
        if (!direct &&
            (item.type == 'media' || item.state == DeliveryState.relayed)) {
          continue;
        }
        try {
          if (item.type == 'media') {
            if (!await _queueManager.canSendMedia(item.id)) continue;
            await _sendQueuedMedia(channel!, key, item);
          } else {
            final bytes = utf8.encode(item.content);
            final payload = base64Encode(await _encryptBytes(
                item.type == 'read' ? [0xff, ...bytes] : bytes, key));
            // An open channel can buffer data for a phone that just went
            // offline. Once its ACK is overdue, always use the durable inbox.
            var sentDirect = false;
            if (direct && item.state != DeliveryState.sent) {
              try {
                await channel!
                    .send(RTCDataChannelMessage(jsonEncode({
                      'type': 'text',
                      'msgId': item.id,
                      'seq': item.sequence,
                      'sentAt': item.createdAt,
                      'payload': payload,
                    })))
                    .timeout(_directTextGrace);
                sentDirect = true;
              } catch (_) {
                // The same ID also deduplicates a late direct delivery.
              }
            }
            if (!sentDirect) {
              unawaited(_relayText(item, payload));
              continue;
            }
          }
          await _queueManager.markSent(item.id,
              ackTimeout:
                  item.type == 'media' ? _ackTimeout * 2 : _directTextGrace);
          await _setSendStatus(item, AckState.sent);
        } catch (error) {
          await _deferSend(item, error);
        }
      }
    } catch (error) {
      debugPrint('Queue flush failed: $error');
    } finally {
      _flushing.remove(peerId);
      if (_flushAgain.remove(peerId)) unawaited(_flushPeerQueue(peerId));
    }
  }

  Future<void> _relayText(QueuedMessage item, String payload) async {
    if (_disposed ||
        _held(item.peerId) ||
        _queueManager.getById(item.id) == null ||
        !_relaying.add(item.id)) {
      return;
    }
    try {
      // Firestore keeps a write pending while this phone is offline. Keep one
      // write per ID and let later messages enter the inbox independently.
      await _signaling.writeRelayMessage(
        toPeerId: item.peerId,
        fromPeerId: myPeerId!,
        msgId: item.id,
        type: 'text',
        encryptedPayload: payload,
        sequence: item.sequence,
        sentAt: item.createdAt,
      );
      if (_disposed) return;
      await _queueManager.markSent(item.id,
          ackTimeout: const Duration(minutes: 1), relayed: true);
      await _setSendStatus(item, AckState.sent);
    } catch (error) {
      if (!_disposed) await _deferSend(item, error);
    } finally {
      _relaying.remove(item.id);
    }
  }

  Future<void> _deferSend(QueuedMessage item, Object error) async {
    final offline = error is TimeoutException ||
        error is SocketException ||
        (error is FirebaseException &&
            const ['unavailable', 'deadline-exceeded', 'network-request-failed']
                .contains(error.code));
    final seconds = offline ? 5 : min(60, 1 << min(item.retryCount + 1, 6));
    await _queueManager.markRetry(item.id,
        delay: Duration(seconds: seconds), offline: offline);
    final exhausted = _queueManager.getById(item.id)?.canRetry == false;
    await _setSendStatus(item, exhausted ? AckState.failed : AckState.pending);
  }

  Future<void> _setSendStatus(QueuedMessage item, AckState state) async {
    if (item.type == 'read') return;
    await _hiveService.updateAckState(item.id, item.peerId, state);
    final row = _hiveService.messagesBox.get(item.id);
    if (row == null ||
        row.peerId != item.peerId ||
        row.isDelivered ||
        !row.isMe) {
      return;
    }
    row.status = state.name;
    await row.save();
  }

  Future<void> _sendQueuedMedia(
    RTCDataChannel channel,
    SecretKey sessionKey,
    QueuedMessage item,
  ) async {
    final file = File(item.content);
    if (!await file.exists()) {
      throw P2PConnectionException(
          'Media file missing for queued message ${item.id}.');
    }

    Uint8List? image;
    final mimeType = item.mimeType ??
        lookupMimeType(file.path) ??
        'application/octet-stream';

    if (mimeType.startsWith('image/')) {
      final compressed = await FlutterImageCompress.compressWithList(
        await _hiveService.attachments.bytes(file),
        quality: 80,
        minWidth: 640,
        minHeight: 640,
      );
      image = compressed;
    }

    final length = image?.length ?? await _hiveService.attachments.length(file);
    final totalChunks = (length / _chunkSize).ceil();
    if (totalChunks == 0 || totalChunks > 16384) {
      throw P2PConnectionException('Unsupported attachment size.');
    }
    final video = image == null
        ? StreamIterator(_hiveService.attachments.read(file))
        : null;
    isSendingMedia = true;
    sendProgress = 0;
    notifyListeners();

    try {
      await channel.send(
        RTCDataChannelMessage(
          jsonEncode(<String, dynamic>{
            'type': 'media_start',
            'msgId': item.id,
            'seq': item.sequence,
            'sentAt': item.createdAt,
            'fileId': item.id,
            'mime': mimeType,
            'totalChunks': totalChunks,
          }),
        ),
      );

      for (var i = 0; i < totalChunks; i++) {
        if (_disposed ||
            _held(item.peerId) ||
            !_hiveService.outboundQueueBox.containsKey(item.id)) {
          return;
        }
        final start = i * _chunkSize;
        final end = min(start + _chunkSize, length);
        if (video != null && !await video.moveNext()) {
          throw const FileSystemException('Incomplete attachment');
        }
        final bytes = image == null
            ? video!.current
            : Uint8List.sublistView(image, start, end);
        if (bytes.length != end - start) {
          throw const FileSystemException('Attachment changed during send.');
        }
        final encryptedChunk = await _encryptBytes(bytes, sessionKey);

        final packet = Uint8List(4 + encryptedChunk.length);
        final byteData = ByteData.sublistView(packet);
        byteData.setUint32(0, i, Endian.big);
        packet.setRange(4, packet.length, encryptedChunk);

        var chunkSent = false;
        for (var attempt = 0; attempt < 3 && !chunkSent; attempt++) {
          try {
            final wait = Stopwatch()..start();
            while (await channel.getBufferedAmount() > 1024 * 1024) {
              if (!_isDataChannelOpen(channel) ||
                  wait.elapsed > _connectAttemptTimeout) {
                throw P2PConnectionException('Media channel stalled.');
              }
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
            await channel.send(RTCDataChannelMessage.fromBinary(packet));
            chunkSent = true;
          } catch (_) {
            if (attempt >= 2) {
              rethrow;
            }
            await Future<void>.delayed(
                Duration(milliseconds: 150 * (attempt + 1)));
          }
        }

        sendProgress = (i + 1) / totalChunks;
        notifyListeners();
      }

      await channel.send(
        RTCDataChannelMessage(
          jsonEncode(<String, dynamic>{
            'type': 'media_end',
            'msgId': item.id,
            'fileId': item.id,
          }),
        ),
      );
    } finally {
      await video?.cancel();
      isSendingMedia = false;
      sendProgress = 0;
      notifyListeners();
    }
  }

  Future<void> _sendAck(String peerId, String msgId) async {
    final channel = _links[peerId]?.dataChannel;
    if (!_isDataChannelOpen(channel)) {
      return;
    }
    await channel!.send(
      RTCDataChannelMessage(
        jsonEncode(<String, dynamic>{
          'type': 'ack',
          'msgId': msgId,
        }),
      ),
    );
  }

  Future<void> _storeInboundText({
    required String peerId,
    required String messageId,
    required String text,
    required int sentAt,
    required int sequence,
  }) async {
    if (_queueManager.isInboundDuplicate(peerId, messageId)) {
      return;
    }

    final storagePeerId = peerId;
    final storedTimestamp = _inboundTimestamp(sentAt);
    await _hiveService.saveMessage(
      MessageModel(
        id: messageId,
        peerId: storagePeerId,
        type: 'text',
        content: text,
        timestamp: storedTimestamp,
        isMe: false,
        status: 'received',
        sequence: sequence,
      ),
    );
    unawaited(
      NotificationService.instance
          .showDirectMessageNotification(
            peerId: storagePeerId,
            body: text,
            messageId: messageId,
          )
          .catchError(
              (Object error) => debugPrint('Notification unavailable: $error')),
    );
    notifyListeners();
  }

  void _handleSignalingError(
      String peerId, Object error, StackTrace stackTrace) {
    final message = _describeError(error);
    _setPeerError(peerId, message);
    debugPrint('Signaling error for peer=$peerId: $error\n$stackTrace');
  }

  void _setPeerError(String peerId, String message) {
    _lastErrorByPeer[peerId] = message;
    peerStatus[peerId] = ConnectionStatus.error;
    notifyListeners();
  }

  void _scheduleReconnect(
    String peerId, {
    String? remotePublicKeyBase64,
    bool immediate = false,
  }) {
    if (_disposed ||
        peerId.isEmpty ||
        peerId == myPeerId ||
        _held(peerId) ||
        !_connectionDemand().contains(peerId)) {
      return;
    }
    if (peerStatus[peerId] == ConnectionStatus.connected ||
        _connectInFlight.containsKey(peerId)) {
      return;
    }

    if (_reconnectTimers.containsKey(peerId)) {
      return;
    }

    final attempt = (_reconnectAttempts[peerId] ?? 0) + 1;
    _reconnectAttempts[peerId] = attempt;

    final normalizedExp = min(6, max(0, attempt - 1));
    final seconds = immediate ? 0 : min(60, 1 << normalizedExp);
    _reconnectTimers[peerId] = Timer(Duration(seconds: seconds), () async {
      _reconnectTimers.remove(peerId);
      if (_disposed || !_connectionDemand().contains(peerId)) return;

      final key = remotePublicKeyBase64 ??
          _hiveService.contactsBox.get(peerId)?.publicKeyBase64 ??
          '';

      try {
        await connectToPeer(peerId, key);
      } catch (_) {
        // connectToPeer already records error and schedules follow-up retry.
      }
    });
  }

  bool _shouldInitiateOffer(String peerId) {
    final local = myPeerId;
    if (local == null || local.isEmpty) {
      return true;
    }
    return local.compareTo(peerId) < 0;
  }

  void _startReconnectLoop() {
    _periodicReconnectTimer?.cancel();
    _periodicReconnectTimer = Timer.periodic(_reconnectLoopInterval, (_) {
      _reconnectDisconnectedContacts();
    });
    unawaited(Future<void>.microtask(_reconnectDisconnectedContacts));
  }

  Set<String> _connectionDemand() => {
        if (_activeChatPeerId != null) _activeChatPeerId!,
        for (final row in _hiveService.outboundQueueBox.values)
          if (row['type'] == 'media' &&
              row['peerId'] is String &&
              (row['retryCount'] as num? ?? 0) <
                  (row['maxRetries'] as num? ?? 12))
            row['peerId'] as String,
      };

  void _reconnectDisconnectedContacts() {
    if (_disposed || !_initialized || myPeerId == null) {
      return;
    }
    for (final peerId in _connectionDemand()) {
      if (peerId.isEmpty || peerId == myPeerId || _held(peerId)) {
        continue;
      }
      final contact = _hiveService.contactsBox.get(peerId);
      if (contact == null) continue;

      final status = peerStatus[peerId];
      final open = _isDataChannelOpen(_links[peerId]?.dataChannel);
      if (open ||
          status == ConnectionStatus.connecting ||
          _connectInFlight.containsKey(peerId) ||
          _reconnectTimers.containsKey(peerId)) {
        continue;
      }

      unawaited(
        connectToPeer(peerId, contact.publicKeyBase64).catchError((_) {
          // Errors are already tracked and surfaced.
        }),
      );
    }
  }

  void _cancelReconnect(String peerId) {
    final existing = _reconnectTimers.remove(peerId);
    existing?.cancel();
  }

  String _describeError(Object error) {
    if (error is FirebaseException) {
      final code = error.code.toLowerCase();
      if (code == 'permission-denied') {
        return 'Firestore access denied. Enable Cloud Firestore API and update Firestore rules.';
      }
      return 'Firestore error (${error.code}): ${error.message ?? 'unknown'}';
    }
    return error.toString();
  }

  Future<void> _cleanupSignalingRoom(_PeerLink link) async {
    final roomId = link.roomId;
    if (roomId == null) {
      return;
    }
    link.roomId = null;

    unawaited(_signaling.deleteRoom(roomId));
  }

  bool _isDataChannelOpen(RTCDataChannel? channel) {
    return channel?.state == RTCDataChannelState.RTCDataChannelOpen;
  }

  bool _isPeerConnectionInactive(RTCPeerConnection pc) {
    final state = pc.connectionState;
    return state == RTCPeerConnectionState.RTCPeerConnectionStateClosed ||
        state == RTCPeerConnectionState.RTCPeerConnectionStateFailed;
  }

  bool _isLinkActive(String peerId, _PeerLink link) {
    final current = _links[peerId];
    return identical(current, link) &&
        !link.disposed &&
        !_disposed &&
        !_held(peerId);
  }

  bool _isBenignClosedPeerError(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('wrong state: closed') ||
        text.contains('peer connection is closed') ||
        text.contains('peerconnection is closed') ||
        text.contains('cannot add ice candidate') && text.contains('closed');
  }

  Map<String, dynamic> _buildRtcConfiguration({required bool relayOnly}) {
    final iceServers = <Map<String, dynamic>>[
      <String, dynamic>{
        'urls': <String>[
          'stun:stun.l.google.com:19302',
          'stun:stun1.l.google.com:19302',
          'stun:stun2.l.google.com:19302',
        ],
      },
    ];

    final turnEnabled = kEnableTurnForTesting || relayOnly;
    if (turnEnabled && kTurnUser.isNotEmpty && kTurnPass.isNotEmpty) {
      iceServers.add(
        <String, dynamic>{
          'urls': <String>[
            'turn:global.relay.metered.ca:80',
            'turn:global.relay.metered.ca:80?transport=tcp',
            'turn:global.relay.metered.ca:443',
            'turns:global.relay.metered.ca:443?transport=tcp',
          ],
          'username': kTurnUser,
          'credential': kTurnPass,
        },
      );
    } else if (turnEnabled && (kTurnUser.isEmpty || kTurnPass.isEmpty)) {
      debugPrint(
        'TURN is enabled but credentials are missing. Continuing with STUN/direct candidates only.',
      );
    }

    return <String, dynamic>{
      'sdpSemantics': 'unified-plan',
      'bundlePolicy': 'max-bundle',
      'rtcpMuxPolicy': 'require',
      'iceTransportPolicy': relayOnly ? 'relay' : 'all',
      'iceServers': iceServers,
    };
  }

  Future<void> _disposeLink(_PeerLink link) async {
    link.disposed = true;
    link.connectionDeadline?.cancel();
    if (identical(_links[link.peerId], link)) {
      await link.incoming;
      await _incomingMediaBuffers.remove(link.peerId)?.discard();
    }
    await link.answerSub?.cancel();
    await link.iceSub?.cancel();
    // Keep session keys — the X25519 keys are stable across sessions,
    // so the derived key stays valid for Firestore relay even when
    // the P2P link is disposed.

    final roomId = link.roomId;
    if (roomId != null) {
      unawaited(_signaling.deleteRoom(roomId));
      link.roomId = null;
    }

    try {
      link.dataChannel?.close();
    } catch (_) {
      // no-op
    }

    try {
      await link.peerConnection.close();
    } catch (_) {
      // no-op
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _removalRetry?.cancel();
    unawaited(_viewingFrames.close());
    _loginRetry?.cancel();
    session?.dispose();
    unawaited(_pairedContacts?.cancel());
    unawaited(_incomingOffersSub?.cancel());
    unawaited(_relayListenerSub?.cancel());
    for (final sub in _presenceKeyWatchers.values) {
      unawaited(sub.cancel());
    }
    _presenceKeyWatchers.clear();
    _periodicReconnectTimer?.cancel();
    _periodicReconnectTimer = null;
    _queueFlushTimer?.cancel();
    _queueFlushTimer = null;
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    for (final link in _links.values) {
      unawaited(_disposeLink(link));
    }
    _links.clear();
    super.dispose();
  }

  Future<Uint8List> _encryptBytes(List<int> plainBytes, SecretKey key) async {
    final random = Random.secure();
    final nonce = List<int>.generate(12, (_) => random.nextInt(256));
    final secretBox =
        await _aes.encrypt(plainBytes, secretKey: key, nonce: nonce);

    return Uint8List.fromList(<int>[
      ...nonce,
      ...secretBox.cipherText,
      ...secretBox.mac.bytes,
    ]);
  }

  Future<Uint8List> _decryptBytes(
      List<int> encryptedBytes, SecretKey key) async {
    final nonce = encryptedBytes.sublist(0, 12);
    final macStart = encryptedBytes.length - 16;
    final cipherText = encryptedBytes.sublist(12, macStart);
    final mac = Mac(encryptedBytes.sublist(macStart));
    final clear = await _aes
        .decrypt(SecretBox(cipherText, nonce: nonce, mac: mac), secretKey: key);
    return Uint8List.fromList(clear);
  }

  Future<KeyPair> _loadOrCreateX25519KeyPair() async {
    final storage = SecureStorageService.instance;
    final existing = await storage.readKey('x25519_private');
    if (existing != null && existing.isNotEmpty) {
      final seed = base64Decode(existing);
      final normalizedSeed = Uint8List.fromList(
          seed.length >= 32 ? seed.sublist(0, 32) : _padTo32(seed));
      return _x25519.newKeyPairFromSeed(normalizedSeed);
    }

    final generated = await _x25519.newKeyPair();
    final privateBytes = await generated.extractPrivateKeyBytes();
    await storage.writeKey('x25519_private', base64Encode(privateBytes));
    return generated;
  }

  List<int> _padTo32(List<int> source) {
    final padded = Uint8List(32);
    padded.setAll(0, source);
    return padded;
  }

  Future<String> _sha256Hex(List<int> bytes) async {
    final digest = (await Sha256().hash(bytes)).bytes;
    final buffer = StringBuffer();
    for (final b in digest) {
      buffer.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  String _extensionForMime(String mimeType) {
    final extension = mimeType.split('/').last;
    if (RegExp(r'^[a-zA-Z0-9]{1,12}$').hasMatch(extension)) return extension;
    return 'bin';
  }

  Future<void> _cacheDisplayName(String peerId, String? name) async {
    if (_disposed || _held(peerId)) return;
    final contact = _hiveService.contactsBox.get(peerId);
    if (contact == null) {
      // An inbox snapshot can arrive before pairing creates the local contact.
      if (name == null) {
        _pendingDisplayNames.remove(peerId);
      } else {
        _pendingDisplayNames[peerId] = name;
      }
      return;
    }
    if (contact.displayName == name) return;
    await _hiveService.saveContact(ContactModel(
      peerId: peerId,
      publicKeyBase64: contact.publicKeyBase64,
      nickname: contact.nickname,
      lastSeen: contact.lastSeen,
      displayName: name,
    ));
  }

  Future<ContactModel> ensureContact(String peerId) async {
    if (_held(peerId)) throw StateError('Peer is not paired.');
    final existing = _hiveService.findContactByPeerId(peerId);
    if (existing != null) return existing;
    final contact = ContactModel(
      peerId: peerId,
      publicKeyBase64: '',
      displayName: _pendingDisplayNames.remove(peerId),
      lastSeen: DateTime.now().millisecondsSinceEpoch,
    );
    await _hiveService.saveContact(contact);
    return contact;
  }

  String _normalizePeerId(String value) => value.trim().toLowerCase();
}

class _PeerLink {
  _PeerLink({
    required this.peerId,
    required this.peerConnection,
    this.dataChannel,
    this.roomId,
  });

  final String peerId;
  final RTCPeerConnection peerConnection;
  RTCDataChannel? dataChannel;
  String? roomId;
  Future<void> incoming = Future<void>.value();
  int queuedBytes = 0;
  DateTime? viewingAck;
  final localCandidates = <RTCIceCandidate>[];
  final remoteCandidates = <RTCIceCandidate>[];
  Timer? connectionDeadline;
  bool remoteDescriptionApplied = false;
  bool disposed = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? answerSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? iceSub;
}

class _MediaBuffer {
  _MediaBuffer({
    required this.staged,
    required this.file,
    required this.fileId,
    required this.messageId,
    required this.sequence,
    required this.sentAt,
    required this.mimeType,
    required this.totalChunks,
  });

  final String fileId;
  final String messageId;
  final int sequence;
  final int sentAt;
  final String mimeType;
  final int totalChunks;
  final File staged;
  final RandomAccessFile file;
  final chunks = <int, (int, int)>{};
  int length = 0;

  Future<void> discard() async {
    try {
      await file.close();
      await staged.delete();
    } on FileSystemException catch (error) {
      debugPrint('Staged media cleanup deferred: $error');
    }
  }
}

class _InboundOrderedMedia {
  const _InboundOrderedMedia({
    required this.messageId,
    required this.sequence,
    required this.sentAt,
    required this.mimeType,
    required this.outputPath,
    required this.storagePeerId,
  });

  final String messageId;
  final int sequence;
  final int sentAt;
  final String mimeType;
  final String outputPath;
  final String storagePeerId;
}
