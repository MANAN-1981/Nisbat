import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'signaling_service.dart';

class WebRTCService {
  WebRTCService(
    this.myUserId, {
    required this.myX25519PublicKey,
    SignalingService? signalingService,
  }) : _signaling = signalingService ?? SignalingService();

  final SignalingService _signaling;
  final String myUserId;
  final String myX25519PublicKey;

  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _dataChannel;
  String? _currentRoomId;
  StreamSubscription? _answerSub;
  StreamSubscription? _iceSub;

  bool get isConnected => _dataChannel?.state == RTCDataChannelState.RTCDataChannelOpen;

  final Map<String, dynamic> _configuration = <String, dynamic>{
    'iceServers': <Map<String, dynamic>>[
      <String, dynamic>{'urls': 'stun:stun.l.google.com:19302'},
    ],
  };

  Future<String?> initiateConnection(String peerId) async {
    await _disposeCurrentConnection();

    _peerConnection = await createPeerConnection(_configuration);
    final dataChannelDict = RTCDataChannelInit()..ordered = true;
    _dataChannel = await _peerConnection!.createDataChannel('chat', dataChannelDict);
    _setupDataChannelListeners();

    _peerConnection!.onIceCandidate = (candidate) {
      if (_currentRoomId == null || candidate.candidate == null) {
        return;
      }
      unawaited(
        _signaling.sendIceCandidate(
          roomId: _currentRoomId!,
          senderPeerId: myUserId,
          candidate: candidate,
        ),
      );
    };

    final offer = await _peerConnection!.createOffer();
    await _peerConnection!.setLocalDescription(offer);

    _currentRoomId = await _signaling.createOfferRoom(
      offer: offer,
      fromPeerId: myUserId,
      toPeerId: peerId,
      fromX25519PublicKey: myX25519PublicKey,
    );

    _answerSub = _signaling.listenForAnswer(
      roomId: _currentRoomId!,
      onAnswer: (answerPayload) async {
        await _peerConnection?.setRemoteDescription(answerPayload.answer);
      },
    );

    _iceSub = _signaling.listenForIceCandidates(
      roomId: _currentRoomId!,
      myPeerId: myUserId,
      onCandidate: (candidate) async {
        await _peerConnection?.addCandidate(candidate);
      },
    );

    return _currentRoomId;
  }

  Future<void> acceptConnection(String roomId, RTCSessionDescription offer) async {
    await _disposeCurrentConnection();
    _currentRoomId = roomId;
    _peerConnection = await createPeerConnection(_configuration);

    _peerConnection!.onDataChannel = (channel) {
      _dataChannel = channel;
      _setupDataChannelListeners();
    };

    _peerConnection!.onIceCandidate = (candidate) {
      if (_currentRoomId == null || candidate.candidate == null) {
        return;
      }
      unawaited(
        _signaling.sendIceCandidate(
          roomId: _currentRoomId!,
          senderPeerId: myUserId,
          candidate: candidate,
        ),
      );
    };

    await _peerConnection!.setRemoteDescription(offer);
    final answer = await _peerConnection!.createAnswer();
    await _peerConnection!.setLocalDescription(answer);

    await _signaling.submitAnswer(
      roomId: roomId,
      answer: answer,
      answererPeerId: myUserId,
      answererX25519PublicKey: myX25519PublicKey,
    );

    _iceSub = _signaling.listenForIceCandidates(
      roomId: roomId,
      myPeerId: myUserId,
      onCandidate: (candidate) async {
        await _peerConnection?.addCandidate(candidate);
      },
    );
  }

  void _setupDataChannelListeners() {
    _dataChannel?.onDataChannelState = (state) {
      debugPrint('DataChannel State: $state');
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        final roomId = _currentRoomId;
        if (roomId != null) {
          unawaited(_signaling.markConnected(roomId: roomId));
          unawaited(_signaling.deleteRoom(roomId));
          _currentRoomId = null;
        }
      }
    };

    _dataChannel?.onMessage = (RTCDataChannelMessage message) {
      if (message.isBinary) {
        return;
      }
      debugPrint('Received P2P Message: ${message.text}');
    };
  }

  void sendMessage(String text) {
    if (isConnected) {
      _dataChannel?.send(RTCDataChannelMessage(text));
    }
  }

  Future<void> reconnect(String peerId) async {
    debugPrint('Attempting ICE restart');
    await initiateConnection(peerId);
  }

  Future<void> dispose() async {
    await _disposeCurrentConnection();
  }

  Future<void> _disposeCurrentConnection() async {
    await _answerSub?.cancel();
    await _iceSub?.cancel();
    _answerSub = null;
    _iceSub = null;

    _dataChannel?.close();
    _dataChannel = null;

    await _peerConnection?.close();
    _peerConnection = null;
    _currentRoomId = null;
  }
}