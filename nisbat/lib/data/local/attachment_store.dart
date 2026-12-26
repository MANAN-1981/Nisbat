import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

class AttachmentStore {
  AttachmentStore(List<int> hiveKey)
      : _key = Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
          secretKey: SecretKey(hiveKey),
          info: utf8.encode('nisbat/attachments/v1'),
        );

  final Future<SecretKey> _key;
  static final _cipher = AesGcm.with256bits();
  static const chunkSize = 48 * 1024;
  static const _overhead = 12 + 16;
  static final _magic = utf8.encode('NISBAT-MEDIA-1');
  static final _headerSize = _magic.length + 16 + 8;

  static Future<Directory> _playbackDir() async =>
      Directory('${(await getTemporaryDirectory()).path}/nisbat-playback');

  static Future<void> clearPlayback() async {
    final dir = await _playbackDir();
    if (await dir.exists()) {
      await for (final entry in dir.list(followLinks: false)) {
        if (entry is File) await entry.delete();
      }
    }
  }

  Future<File> playback(File source) async {
    final dir = await (await _playbackDir()).create();
    final output = File('${dir.path}/${const Uuid().v4()}.mp4');
    try {
      final sink = await output.open(mode: FileMode.write);
      try {
        await for (final chunk in read(source)) {
          await sink.writeFrom(chunk);
        }
      } finally {
        await sink.close();
      }
      return output;
    } catch (_) {
      if (await output.exists()) await output.delete();
      rethrow;
    }
  }

  Future<Uint8List> bytes(File file) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in read(file)) {
      out.add(chunk);
    }
    return out.takeBytes();
  }

  // Each authenticated frame binds its file, position and total plaintext length.
  static List<int> _aad(List<int> header, int index) =>
      [...header, ...(ByteData(4)..setUint32(0, index)).buffer.asUint8List()];

  static int _size(Uint8List header, int diskSize) {
    if (header.length != _headerSize || !_hasMagic(header)) {
      throw const FormatException('Missing encrypted attachment header');
    }
    final size = ByteData.sublistView(header).getUint64(_headerSize - 8);
    if (size <= 0 ||
        size > 16384 * chunkSize ||
        diskSize !=
            _headerSize +
                size +
                ((size + chunkSize - 1) ~/ chunkSize) * _overhead) {
      throw const FormatException('Invalid attachment size');
    }
    return size;
  }

  static bool _hasMagic(List<int> data) =>
      data.length >= _magic.length &&
      ascii.decode(data.sublist(0, _magic.length), allowInvalid: true) ==
          'NISBAT-MEDIA-1';

  Future<int> length(File source) async {
    final file = await source.open();
    try {
      return _size(await file.read(_headerSize), await file.length());
    } finally {
      await file.close();
    }
  }

  Stream<Uint8List> read(File source) async* {
    final file = await source.open();
    try {
      final header = await file.read(_headerSize);
      var remaining = _size(header, await file.length());
      for (var i = 0; remaining > 0; i++) {
        final count = remaining.clamp(1, chunkSize);
        final frame = await file.read(count + _overhead);
        if (frame.length != count + _overhead) {
          throw const FormatException('Incomplete attachment');
        }
        final box =
            SecretBox.fromConcatenation(frame, nonceLength: 12, macLength: 16);
        yield Uint8List.fromList(await _cipher.decrypt(box,
            secretKey: await _key, aad: _aad(header, i)));
        remaining -= count;
      }
    } finally {
      await file.close();
    }
  }

  Future<void> write(File target, int length, Stream<List<int>> source,
      {bool replacingLegacy = false}) async {
    if (length <= 0 || length > 16384 * chunkSize) {
      throw const FormatException('Unsupported attachment size');
    }
    final random = Random.secure();
    final header = Uint8List.fromList([
      ..._magic,
      ...List.generate(16, (_) => random.nextInt(256)),
      ...(ByteData(8)..setUint64(0, length)).buffer.asUint8List(),
    ]);
    final temp = File('${target.path}.${const Uuid().v4()}.part');
    try {
      final output = await temp.open(mode: FileMode.write);
      try {
        await output.writeFrom(header);
        final pending = BytesBuilder();
        var total = 0;
        var index = 0;
        await for (final block in source) {
          total += block.length;
          if (total > length) throw const FormatException('Attachment grew');
          var offset = 0;
          while (offset < block.length) {
            final end =
                (offset + chunkSize - pending.length).clamp(0, block.length);
            pending.add(block.sublist(offset, end));
            offset = end;
            if (pending.length == chunkSize ||
                (total == length && offset == block.length)) {
              final box = await _cipher.encrypt(pending.takeBytes(),
                  secretKey: await _key, aad: _aad(header, index++));
              await output.writeFrom(box.concatenation());
            }
          }
        }
        if (total != length) {
          throw const FormatException('Incomplete attachment');
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (replacingLegacy) await read(temp).drain<void>();
      await temp.rename(target.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  bool isManagedPath(String path) =>
      File(path)
          .parent
          .uri
          .pathSegments
          .where((s) => s.isNotEmpty)
          .lastOrNull ==
      'managed_media';

  // Sweep only app-generated files in this profile before transports start.
  // Legacy directories also contain user files and other profiles.
  Future<void> recoverManaged(
      Directory activeDirectory, Iterable<String> retainedPaths) async {
    final media = Directory('${activeDirectory.path}/managed_media');
    if (await FileSystemEntity.type(media.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    const id =
        r'[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}';
    final generated =
        RegExp('^$id' r'\.[a-zA-Z0-9]{1,12}(?:\.(?:' '$id' r'\.)?part)?$');
    final retained = {
      for (final path in retainedPaths)
        if (path.isNotEmpty)
          File(path).uri.pathSegments.lastOrNull?.toLowerCase(),
    };
    await for (final entry in media.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (generated.hasMatch(name) && !retained.contains(name.toLowerCase())) {
        try {
          await entry.delete();
        } on FileSystemException {
          // Retry on the next startup without blocking access to history.
        }
      }
    }
  }

  Future<void> protectLegacy(File file, Directory documents) async {
    if (!await file.exists()) return;
    final managed = isManagedPath(file.path);
    final owner = managed ? file.parent.parent : file.parent;
    final parent = await owner.resolveSymbolicLinks();
    final root = await documents.resolveSymbolicLinks();
    final profile = owner.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (managed && await FileSystemEntity.isLink(file.parent.path)) {
      throw const FormatException('Invalid media directory');
    }
    if (parent != root &&
        !(RegExp(r'^profile_[a-zA-Z0-9_-]+$').hasMatch(profile) &&
            parent == '$root${Platform.pathSeparator}$profile')) {
      throw const FormatException('Attachment outside app documents');
    }
    final name = file.uri.pathSegments.last;
    final generated =
        RegExp(r'^([a-f0-9-]{36}|media_[0-9]+)\.[a-zA-Z0-9]{1,12}$');
    final media = RegExp(
        r'^[a-zA-Z0-9_-]+\.(jpe?g|png|gif|heic|webp|mp4|mov|quicktime|mkv|webm|avi|3gp|bin)$',
        caseSensitive: false);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        (!generated.hasMatch(name) && !media.hasMatch(name))) {
      throw const FormatException('Unsupported legacy media path');
    }
    final input = await file.open();
    try {
      if (_hasMagic(await input.read(_headerSize))) return;
    } finally {
      await input.close();
    }
    await write(file, await file.length(), file.openRead(),
        replacingLegacy: true);
  }
}
