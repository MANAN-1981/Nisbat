import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:uuid/uuid.dart';

import '../data/local/hive_service.dart';

class PeerSession {
  final _ready = Completer<void>();
  Future<void> get ready => _ready.future;
  StreamSubscription<dynamic>? _contacts;
  final _db = FirebaseFirestore.instance;

  static Future<Map<String, dynamic>> loginProof(
      KeyPair pair, String project, int issuedAt) async {
    final signature = await Ed25519()
        .sign(utf8.encode('nisbat-login-v1/$project/$issuedAt'), keyPair: pair);
    return {
      'publicKey': base64Encode(
          (await pair.extractPublicKey() as SimplePublicKey).bytes),
      'signature': base64Encode(signature.bytes),
      'issuedAt': issuedAt,
    };
  }

  Future<void> start(KeyPair pair, String uid) async {
    final auth = FirebaseAuth.instance;
    if (auth.currentUser?.uid != uid) {
      if (auth.currentUser != null) await auth.signOut();
      final project = Firebase.app().options.projectId;
      final http = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        final request = await http.postUrl(
            Uri.https('us-central1-$project.cloudfunctions.net', '/peerLogin'));
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(await loginProof(
            pair, project, DateTime.now().millisecondsSinceEpoch)));
        final response =
            await request.close().timeout(const Duration(seconds: 15));
        if (response.statusCode != 200) {
          throw StateError('Peer sign-in unavailable');
        }
        final data = jsonDecode(await response
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 10)));
        final result =
            await auth.signInWithCustomToken(data['token'] as String);
        if (result.user?.uid != uid) {
          await auth.signOut();
          throw StateError('Incorrect peer session');
        }
      } finally {
        http.close(force: true);
      }
    }
    final contacts = HiveService.instance.contactsBox;
    final grants = _db.collection('access').doc(uid).collection('contacts');
    // Reconcile saved contacts locally without waiting for the network on restart.
    for (final contact in contacts.values) {
      final peer = contact.peerId;
      if (peer != uid && RegExp(r'^[a-f0-9]{64}$').hasMatch(peer)) {
        unawaited(grants.doc(peer).set({}).catchError((Object _) {}));
      }
    }
    _contacts = contacts.watch().listen((event) {
      if (event.deleted &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(event.key.toString())) {
        unawaited(grants
            .doc(event.key.toString())
            .delete()
            .catchError((Object _) {}));
      }
    });
    _ready.complete();
  }

  Future<String> invite(String uid) async {
    await ready.timeout(const Duration(seconds: 12));
    final code = const Uuid().v4();
    await _db.doc('access/$uid/invites/$code').set({
      'createdAt': FieldValue.serverTimestamp(),
    }).timeout(const Duration(seconds: 12));
    return code;
  }

  Future<void> join(String me, String owner, String code) async {
    await ready.timeout(const Duration(seconds: 12));
    if (me == owner || !RegExp(r'^[a-f0-9-]{36}$').hasMatch(code)) {
      throw const FormatException('Invalid pairing invitation');
    }
    final batch = _db.batch();
    batch.set(_db.doc('access/$owner/contacts/$me'), {'invite': code});
    batch.delete(_db.doc('access/$owner/invites/$code'));
    batch.set(_db.doc('access/$me/contacts/$owner'), <String, dynamic>{});
    await batch.commit().timeout(const Duration(seconds: 15));
  }

  void dispose() => _contacts?.cancel();
}
