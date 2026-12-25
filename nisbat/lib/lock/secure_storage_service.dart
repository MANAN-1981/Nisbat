import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class SecureStorageService {
  SecureStorageService._();

  static final SecureStorageService instance = SecureStorageService._();

  static const String _kPasscodeHash = 'lock_passcode_hash';
  static const String _kPasscodeSet = 'lock_passcode_set';
  static const String _retryKey = 'lock_retry_state_v1';

  final FlutterSecureStorage _storage = const FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
    aOptions: AndroidOptions(),
  );

  Future<void> savePasscode(String rawPasscode) async {
    await _storage.write(key: _kPasscodeHash, value: _hash(rawPasscode));
    await _storage.write(key: _kPasscodeSet, value: 'true');
  }

  Future<bool> verifyPasscode(String rawPasscode) async {
    final storedHash = await _storage.read(key: _kPasscodeHash);
    if (storedHash == null || storedHash.isEmpty) {
      return false;
    }
    return _hash(rawPasscode) == storedHash;
  }

  Future<bool> isPasscodeSet() async {
    final flag = await _storage.read(key: _kPasscodeSet);
    return flag == 'true';
  }

  Future<void> clearAll() async {
    await _storage.delete(key: _retryKey);
    await _storage.delete(key: _kPasscodeHash);
    await _storage.delete(key: _kPasscodeSet);
  }

  Future<(int, DateTime?)> readRetries() async {
    final raw = await _storage.read(key: _retryKey);
    if (raw == null) return (0, null);
    final data = jsonDecode(raw);
    if (data case [int count, int deadline]
        when count >= 0 &&
            count < 5 &&
            deadline >= 0 &&
            (deadline == 0 || count == 0)) {
      return (
        count,
        deadline == 0 ? null : DateTime.fromMillisecondsSinceEpoch(deadline)
      );
    }
    throw const FormatException('Invalid passcode retry state');
  }

  Future<void> writeRetries(int failures, DateTime? until) => _storage.write(
      key: _retryKey,
      value: jsonEncode([failures, until?.millisecondsSinceEpoch ?? 0]));

  String hashForCompareOnly(String rawPasscode) => _hash(rawPasscode);

  String _hash(String rawPasscode) {
    return sha512.convert(utf8.encode(rawPasscode)).toString();
  }
}
