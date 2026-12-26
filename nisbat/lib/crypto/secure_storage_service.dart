// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class SecureStorageService {
  SecureStorageService._();

  static final SecureStorageService instance = SecureStorageService._();

  String _profile = '';
  String get profile => _profile;
  // Keep existing accounts intact. A new profile's single activation key
  // selects both its Hive directory and its private Firebase namespace.
  static const importedProfilePrefix = 'profile_scoped_';
  bool get requiresPairing => _profile.startsWith(importedProfilePrefix);

  Future<void> loadProfile() async {
    _profile = await _storage.read(
          key: 'active_profile',
          aOptions: _androidOptions,
          iOptions: _iosOptions,
        ) ??
        '';
    if (_profile.isNotEmpty &&
        !RegExp(r'^profile_[a-zA-Z0-9_-]+$').hasMatch(_profile)) {
      throw const FormatException('Invalid storage profile');
    }
  }

  // Switch the identity and its Hive directory together on the next launch.
  Future<void> stageProfile(String name, Map<String, String> keys) async {
    if (!name.startsWith(importedProfilePrefix) ||
        !RegExp(r'^profile_[a-zA-Z0-9_-]+$').hasMatch(name)) {
      throw const FormatException('Invalid import profile');
    }
    for (final entry in keys.entries) {
      await _storage.write(
          key: '${name}_${entry.key}',
          value: entry.value,
          aOptions: _androidOptions,
          iOptions: _iosOptions);
    }
    await _storage.write(
        key: 'active_profile',
        value: name,
        aOptions: _androidOptions,
        iOptions: _iosOptions);
  }

  String _key(String name) => _profile.isEmpty ? name : '${_profile}_$name';

  Future<Directory> mediaDirectory(Directory docs) async {
    final root = _profile.isEmpty ? docs.path : '${docs.path}/$_profile';
    final directory = Directory('$root/managed_media');
    if (await FileSystemEntity.isLink(directory.path)) {
      throw const FileSystemException('Invalid media directory');
    }
    return directory.create();
  }

  static const FlutterSecureStorage _storage = FlutterSecureStorage();
  static const AndroidOptions _androidOptions =
      AndroidOptions(encryptedSharedPreferences: true);
  static const IOSOptions _iosOptions =
      IOSOptions(accessibility: KeychainAccessibility.first_unlock);

  Future<void> writeKey(String key, String value) async {
    try {
      await _storage.write(
        key: _key(key),
        value: value,
        aOptions: _androidOptions,
        iOptions: _iosOptions,
      );
    } catch (error, stackTrace) {
      debugPrint('SecureStorageService.writeKey failed: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<String?> readKey(String key) async {
    try {
      return await _storage.read(
        key: _key(key),
        aOptions: _androidOptions,
        iOptions: _iosOptions,
      );
    } catch (error, stackTrace) {
      debugPrint('SecureStorageService.readKey failed: $error\n$stackTrace');
      rethrow;
    }
  }

  Future<void> deleteKey(String key) async {
    try {
      await _storage.delete(
        key: _key(key),
        aOptions: _androidOptions,
        iOptions: _iosOptions,
      );
    } catch (error, stackTrace) {
      debugPrint('SecureStorageService.deleteKey failed: $error\n$stackTrace');
      rethrow;
    }
  }
}
