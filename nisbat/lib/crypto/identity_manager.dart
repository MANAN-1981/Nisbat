import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import 'secure_storage_service.dart';

class IdentityManager {
  IdentityManager._();

  static final IdentityManager instance = IdentityManager._();

  static const String _privateKeyStorageKey = 'ed25519_private';

  final Ed25519 _algorithm = Ed25519();
  final SecureStorageService _secureStorage = SecureStorageService.instance;

  Future<KeyPair> getOrCreateIdentity() async {
    try {
      final existingBase64 = await _secureStorage.readKey(_privateKeyStorageKey);
      if (existingBase64 != null && existingBase64.isNotEmpty) {
        final privateKeyBytes = base64Decode(existingBase64);
        final seed = _seedFromPrivateBytes(privateKeyBytes);
        return _algorithm.newKeyPairFromSeed(seed);
      }

      final keyPair = await _algorithm.newKeyPair();
      final privateKeyBytes = await keyPair.extractPrivateKeyBytes();
      await _secureStorage.writeKey(
        _privateKeyStorageKey,
        base64Encode(privateKeyBytes),
      );
      return keyPair;
    } catch (error, stackTrace) {
      debugPrint('IdentityManager.getOrCreateIdentity failed: $error\n$stackTrace');
      rethrow;
    }
  }

  String publicKeyToBase64(SimplePublicKey key) => base64Encode(key.bytes);

  SimplePublicKey base64ToPublicKey(String b64) {
    return SimplePublicKey(
      base64Decode(b64),
      type: KeyPairType.ed25519,
    );
  }

  Uint8List _seedFromPrivateBytes(List<int> privateKeyBytes) {
    if (privateKeyBytes.length >= 32) {
      return Uint8List.fromList(privateKeyBytes.sublist(0, 32));
    }
    final seed = Uint8List(32);
    seed.setAll(0, privateKeyBytes);
    return seed;
  }
}
