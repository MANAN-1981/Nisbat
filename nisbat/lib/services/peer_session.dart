import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:uuid/uuid.dart';

import '../crypto/secure_storage_service.dart';

String pairingError(Object? error, {bool scanning = false}) {
  if (error is FirebaseException && error.code == 'permission-denied') {
    return scanning
        ? 'Invitation denied or expired. Ask your contact to refresh the QR code.'
        : 'The server denied permission to create a pairing code.';
  }
  if (error is FirebaseAuthException &&
      error.code != 'network-request-failed') {
    return 'Nisbat could not authenticate this device. Check the sign-in service.';
  }
  if (error is TimeoutException ||
      error is IOException ||
      (error is FirebaseException &&
          ['network-request-failed', 'unavailable'].contains(error.code))) {
    return 'Cannot reach Nisbat. Check your internet connection and retry.';
  }
  return scanning
      ? 'Pairing failed. Ask your contact for a fresh code.'
      : 'Could not create a pairing code. Please retry.';
}

class PeerSession {
  final _ready = Completer<String>();
  Future<String> get ready => _ready.future;
  bool _disposed = false;
  final _db = firestore;
  static FirebaseApp get _app {
    final storage = SecureStorageService.instance;
    return storage.requiresPairing
        ? Firebase.app(storage.profile)
        : Firebase.app();
  }

  static FirebaseFirestore get firestore =>
      FirebaseFirestore.instanceFor(app: _app);

  static User? get currentUser =>
      FirebaseAuth.instanceFor(app: _app).currentUser;

  static Future<void> initializeProfile() async {
    final storage = SecureStorageService.instance;
    if (!storage.requiresPairing ||
        Firebase.apps.any((app) => app.name == storage.profile)) {
      return;
    }
    await Firebase.initializeApp(
        name: storage.profile, options: Firebase.app().options);
  }

  static final _peer = RegExp(r'^[a-f0-9]{64}$');
  static final _code = RegExp(
      r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$');

  // Corresponds to myPeer() in firestore.rules.
  static String peerIdFor(String uid) =>
      sha256.convert(utf8.encode(uid)).toString();

  static ({String owner, String code})? parseInvite(String raw) {
    if (raw.length != 110 || !raw.startsWith('NISBAT:2|')) return null;
    final parts = raw.split('|');
    if (parts.length != 3 ||
        !_peer.hasMatch(parts[1]) ||
        !_code.hasMatch(parts[2])) {
      return null;
    }
    return (owner: parts[1], code: parts[2]);
  }

  Future<String> start() async {
    if (_disposed) throw StateError('Session closed');
    if (_ready.isCompleted) return ready;
    final auth = FirebaseAuth.instanceFor(app: _app);
    var user = auth.currentUser;
    if (user == null || !user.isAnonymous) {
      user =
          (await auth.signInAnonymously().timeout(const Duration(seconds: 15)))
              .user;
    }
    if (user == null || !user.isAnonymous || user.uid.isEmpty) {
      throw StateError('Device sign-in failed');
    }
    if (_disposed) throw StateError('Session closed');
    final me = peerIdFor(user.uid);
    _ready.complete(me);
    return me;
  }

  Future<void> revoke(String peer) async {
    if (!_peer.hasMatch(peer)) return; // Legacy local contact.
    final me = await ready;
    await _db.doc('v2_access/$me/contacts/$peer').delete();
  }

  Stream<({String peer, String? invite})> pairedContacts(String me) async* {
    final grants = _db.collection('v2_access/$me/contacts');
    await for (final snapshot
        in grants.snapshots(includeMetadataChanges: true)) {
      if (snapshot.metadata.isFromCache) continue;
      for (final doc in snapshot.docs) {
        if (doc.metadata.hasPendingWrites ||
            !_peer.hasMatch(doc.id) ||
            doc.id == me) {
          continue;
        }
        final invite = doc.data()['invite'];
        if (invite != null && (invite is! String || !_code.hasMatch(invite))) {
          continue;
        }
        yield (peer: doc.id, invite: invite as String?);
      }
    }
  }

  Future<String> invite(String uid) async {
    if (uid != await ready) throw StateError('Incorrect device');
    final code = const Uuid().v4();
    await _db.doc('v2_access/$uid/invites/current').set({
      'code': code,
      'createdAt': FieldValue.serverTimestamp(),
    }).timeout(const Duration(seconds: 12));
    return code;
  }

  Future<void> join(String me, String owner, String code) async {
    if (me != await ready ||
        me == owner ||
        !_peer.hasMatch(owner) ||
        !_code.hasMatch(code)) {
      throw const FormatException('Invalid pairing invitation');
    }
    final batch = _db.batch();
    batch.set(_db.doc('v2_access/$owner/contacts/$me'), {'invite': code});
    batch.delete(_db.doc('v2_access/$owner/invites/current'));
    batch.set(_db.doc('v2_access/$me/contacts/$owner'), <String, dynamic>{});
    await batch.commit().timeout(const Duration(seconds: 15));
  }

  void dispose() {
    _disposed = true;
  }
}
