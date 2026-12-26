import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../crypto/secure_storage_service.dart';
import '../data/local/hive_service.dart';
import '../data/local/attachment_store.dart';
import '../domain/entities/contact_model.dart';
import '../domain/entities/message_ack.dart';
import '../domain/entities/message_model.dart';

class MigrationService {
  MigrationService();
  static final instance = MigrationService();
  static const qrPrefix = 'NISBAT_MIGRATE:';
  static const _keyNames = [
    'ed25519_private',
    'x25519_private',
    'hive_encryption_key'
  ];
  final _progressController = StreamController<int>.broadcast();
  final _statusController = StreamController<String>.broadcast();
  Stream<int> get progressStream => _progressController.stream;
  Stream<String> get statusStream => _statusController.stream;
  ServerSocket? _server;
  bool _importing = false;
  bool _exporting = false;
  bool _restartRequired = false;

  List<Box<dynamic>> get _boxes {
    final hive = HiveService.instance;
    return [
      hive.contactsBox,
      hive.messagesBox,
      hive.messageAcksBox,
      hive.outboundQueueBox,
      hive.inboundDedupBox,
      hive.chatReadBox,
      hive.localNicknamesBox,
      hive.appMetaBox,
      hive.recoveryBox,
    ];
  }

  Future<MigrationQrOffer> startQrExportSession({
    Duration ttl = const Duration(minutes: 5),
  }) async {
    if (_exporting || _importing || _restartRequired) {
      throw StateError('Finish the current transfer or restart the app.');
    }
    await _server?.close();
    final host = await _resolveBestLocalIpv4();
    final server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    final now = DateTime.now();
    final offer = MigrationQrOffer(
      host: host,
      port: server.port,
      token: base64UrlEncode(Hive.generateSecureKey()),
      issuedAt: now,
      expiresAt: now.add(ttl),
    );
    unawaited(_serve(server, offer, ttl));
    return offer;
  }

  Future<void> stopWaiting() async {
    final server = _server;
    _server = null;
    await server?.close();
  }

  // Capture only a quiet interval across all boxes. Changes after capture
  // belong to the next transfer and cannot change these encrypted copies.
  Future<Set<String>> _snapshot(
      Directory stage, List<Box<dynamic>> boxes) async {
    final hive = HiveService.instance;
    var changed = false;
    final watches = <StreamSubscription<BoxEvent>>[];
    try {
      for (final box in boxes) {
        watches.add(box.watch().listen((_) => changed = true));
      }
      for (var attempt = 0; attempt < 3; attempt++) {
        changed = false;
        for (final box in boxes) {
          await box.flush();
          await File(box.path!).copy('${stage.path}/${box.name}.hive');
          if (changed) break;
        }
        if (changed) continue;
        return {
          for (final row in hive.messagesBox.values)
            if (row.type == 'image' || row.type == 'video') row.content,
          for (final row in hive.outboundQueueBox.values)
            if (row['type'] == 'media' && row['content'] is String)
              row['content'] as String,
        };
      }
      throw StateError(
          'History changed during export. Please retry when idle.');
    } finally {
      for (final watch in watches) {
        await watch.cancel();
      }
    }
  }

  Future<void> _serve(
      ServerSocket server, MigrationQrOffer offer, Duration ttl) async {
    Socket? client;
    try {
      _progressController.add(0);
      _statusController.add('Waiting for the new device…');
      client = await server.first.timeout(ttl);
      if (_server != server || DateTime.now().isAfter(offer.expiresAt)) return;
      _exporting = true;
      final transfer = _Transfer(client, offer.token, sending: true);
      if (await transfer.readJson() != 'ready') {
        throw const FormatException('Invalid handshake');
      }
      _statusController.add('Transferring encrypted history and attachments…');
      final keys = <String, String>{};
      for (final name in _keyNames) {
        final value = await SecureStorageService.instance.readKey(name);
        if (value == null) throw StateError('Missing device key.');
        keys[name] = value;
      }
      await transfer.sendJson(keys);
      final hive = HiveService.instance;
      await hive.protectMedia();
      if (hive.pendingMediaProtection > 0) {
        throw StateError(
            'Resolve the attachment protection warning before migration.');
      }
      final stage = await Directory.systemTemp.createTemp('nisbat_export_');
      final Set<String> files;
      try {
        final boxes = _boxes;
        files = await _snapshot(stage, boxes);
        for (final box in boxes) {
          final copy = File('${stage.path}/${box.name}.hive');
          await transfer.sendJson([box.name, await copy.length()]);
          await for (final chunk in copy.openRead()) {
            await transfer.send(chunk);
          }
        }
      } finally {
        await stage.delete(recursive: true);
      }
      _progressController.add(50);
      await transfer.sendJson(files.length);
      var sent = 0;
      for (final path in files) {
        final file = File(path);
        final size = await file.exists() ? await file.length() : -1;
        if (size >= 0) await hive.attachments.length(file);
        await transfer.sendJson([path, size]);
        if (size > 0) {
          await for (final chunk in file.openRead(0, size)) {
            await transfer.send(chunk);
          }
        }
        _progressController.add(50 + (45 * ++sent ~/ files.length));
      }
      await transfer.sendJson('complete');
      if (await transfer.readJson() != 'saved') {
        throw const FormatException('Restore unconfirmed');
      }
      _progressController.add(100);
      _statusController.add('New device confirmed the transfer.');
    } catch (error) {
      if (_server == server) {
        _statusController
            .add('Transfer stopped. Reopen export to retry. $error');
      }
    } finally {
      client?.destroy();
      if (_server == server) _server = null;
      if (client != null) _exporting = false;
      await server.close();
    }
  }

  Future<void> importFromQrCode(String qrRawData) async {
    if (_importing || _exporting || _restartRequired) {
      throw StateError('Finish the current transfer or restart the app.');
    }
    if (!qrRawData.startsWith(qrPrefix)) {
      throw const FormatException('Invalid migration QR.');
    }
    final encoded = qrRawData.substring(qrPrefix.length);
    final offer = jsonDecode(utf8.decode(base64Url.decode(encoded)));
    if (offer is! Map || (offer['v'] != 3 && offer['v'] != 4)) {
      throw const FormatException(
          'Update Nisbat on both phones and generate a new QR.');
    }
    final address = InternetAddress.tryParse(offer['host'].toString());
    final port = offer['port'];
    final token = offer['token'];
    final expires = offer['expiresAtMs'];
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        token is! String ||
        base64Url.decode(token).length != 32 ||
        expires is! int ||
        expires <= DateTime.now().millisecondsSinceEpoch) {
      throw const FormatException(
          'Invalid or expired QR. Generate a new QR on the old phone.');
    }
    _importing = true;
    Socket? socket;
    Directory? staged;
    try {
      _progressController.add(0);
      _statusController.add('Connecting to the old device…');
      socket = await Socket.connect(address, port,
          timeout: const Duration(seconds: 10));
      final transfer = _Transfer(socket, token, sending: false);
      await transfer.sendJson('ready');
      final keys = Map<String, String>.from(await transfer.readJson() as Map);
      if (keys.length != _keyNames.length ||
          !_keyNames.every((name) =>
              keys.containsKey(name) &&
              base64Decode(keys[name]!).length == 32)) {
        throw const FormatException('Incomplete device identity.');
      }
      final docs = await getApplicationDocumentsDirectory();
      final name =
          '${SecureStorageService.importedProfilePrefix}${const Uuid().v4()}';
      staged = await Directory('${docs.path}/$name').create();
      _statusController.add('Receiving history…');
      for (final box in _boxes) {
        final header = await transfer.readJson() as List;
        if (header.first != box.name) {
          throw const FormatException('Unexpected history file.');
        }
        await transfer.receiveFile(
            File('${staged.path}/incoming_${box.name}.hive'),
            header.last as int);
      }
      _progressController.add(50);
      _statusController.add('Receiving attachments…');
      final count = await transfer.readJson() as int;
      if (count < 0 || count > 100000) {
        throw const FormatException('Invalid attachment count.');
      }
      final paths = <String, String>{};
      final attachments =
          AttachmentStore(base64Decode(keys['hive_encryption_key']!));
      var unavailable = 0;
      for (var i = 0; i < count; i++) {
        final header = await transfer.readJson() as List;
        final oldPath = header.first as String;
        final size = header.last as int;
        if (paths.containsKey(oldPath)) {
          throw const FormatException('Duplicate attachment manifest entry.');
        }
        if (size == -1) {
          paths[oldPath] = '';
          unavailable++;
          continue;
        }
        final extension =
            RegExp(r'\.[a-zA-Z0-9]{1,10}$').firstMatch(oldPath)?.group(0) ??
                '.bin';
        final output = File('${staged.path}/media_$i$extension');
        await transfer.receiveFile(output, size);
        await attachments.read(output).drain<void>();
        paths[oldPath] = output.path;
        _progressController.add(50 + (45 * (i + 1) ~/ count));
      }
      if (await transfer.readJson() != 'complete') {
        throw const FormatException('Transfer interrupted.');
      }
      _statusController.add('Verifying history…');
      final cipher = HiveAesCipher(base64Decode(keys['hive_encryption_key']!));
      for (final box in _boxes) {
        await _verifyAndRemap(staged, box.name, cipher, paths);
      }
      await SecureStorageService.instance.stageProfile(name, keys);
      _restartRequired = true;
      _progressController.add(100);
      _statusController.add('Saved. Restart Nisbat on this phone.');
      missingAttachments = unavailable;
      try {
        await transfer.sendJson('saved');
      } on SocketException {
        // The validated profile has already been committed locally.
      }
    } finally {
      socket?.destroy();
      _importing = false;
      if (!_restartRequired && staged != null) {
        await staged.delete(recursive: true);
      }
    }
  }

  int missingAttachments = 0;

  Future<void> _verifyAndRemap(Directory dir, String name, HiveCipher cipher,
      Map<String, String> paths) async {
    String remap(String oldPath) =>
        paths[oldPath] ??
        (throw const FormatException('Missing attachment manifest entry.'));

    final box = await Hive.openBox('incoming_$name',
        path: dir.path, encryptionCipher: cipher, crashRecovery: false);
    final source = File(box.path!);
    try {
      for (final key in box.keys.toList()) {
        final value = box.get(key);
        switch (name) {
          case 'messages':
            final row = value as MessageModel;
            if (row.type == 'text') continue;
            await box.put(
                key,
                MessageModel(
                  id: row.id,
                  peerId: row.peerId,
                  type: row.type,
                  content: remap(row.content),
                  timestamp: row.timestamp,
                  isMe: row.isMe,
                  status: row.status,
                  sequence: row.sequence,
                  receivedAt: row.receivedAt,
                ));
            break;
          case 'outbound_queue':
            final item = Map<String, dynamic>.from(value as Map);
            if (item['type'] == 'media' && item.containsKey('content')) {
              item['content'] = remap(item['content'] as String);
              await box.put(key, item);
            }
            break;
          case 'app_meta':
            if (key == HiveService.schemaKey) HiveService.checkSchema(value);
            if (value is! String) {
              throw const FormatException('Invalid metadata');
            }
            if (key == HiveService.normalizedKey) await box.delete(key);
            if (key is String &&
                key.startsWith('removed:') &&
                value == 'pending') {
              await box.put(key, 'revoked');
            }
            break;
          case 'legacy_recovery':
            if (value is! Map) {
              throw const FormatException('Invalid recovery record');
            }
            break;
          case 'contacts':
            if (value is! ContactModel) {
              throw const FormatException('Invalid contact');
            }
            break;
          case 'message_acks':
            if (value is! MessageAck) {
              throw const FormatException('Invalid receipt');
            }
            break;
          case 'inbound_dedup':
          case 'chat_reads':
            if (value is! int) throw const FormatException('Invalid timestamp');
            break;
          default:
            if (value is! String) {
              throw const FormatException('Invalid metadata');
            }
        }
      }
    } finally {
      await box.close();
    }
    await source.rename('${dir.path}/$name.hive');
  }

  String buildQrData(MigrationQrOffer offer) {
    final payload = jsonEncode(<String, dynamic>{
      'v': 4,
      'host': offer.host,
      'port': offer.port,
      'token': offer.token,
      'issuedAtMs': offer.issuedAt.millisecondsSinceEpoch,
      'expiresAtMs': offer.expiresAt.millisecondsSinceEpoch,
    });
    final encoded = base64Url.encode(utf8.encode(payload));
    return '$qrPrefix$encoded';
  }

  Future<String> _resolveBestLocalIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );

      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.isLoopback) {
            continue;
          }
          final ip = addr.address;
          if (_looksPrivateIpv4(ip)) {
            return ip;
          }
        }
      }

      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback) {
            return addr.address;
          }
        }
      }
    } catch (_) {
      // Fallback below.
    }
    throw const SocketException('Join the same Wi-Fi network on both phones.');
  }

  bool _looksPrivateIpv4(String ip) {
    return ip.startsWith('10.') ||
        ip.startsWith('192.168.') ||
        (ip.startsWith('172.') &&
            int.parse(ip.split('.')[1]) >= 16 &&
            int.parse(ip.split('.')[1]) <= 31);
  }
}

// Frames are authenticated independently, including their direction and position.
// The random QR key never travels on the socket.
class _Transfer {
  _Transfer(this.socket, String token, {required this.sending})
      : key = SecretKey(base64Url.decode(token)),
        input = StreamIterator(_frames(socket));
  final Socket socket;
  final bool sending;
  final SecretKey key;
  final StreamIterator<Uint8List> input;
  final cipher = AesGcm.with256bits();
  int written = 0;
  int read = 0;

  static Stream<Uint8List> _frames(Socket socket) async* {
    final line = BytesBuilder(copy: false);
    await for (final bytes in socket) {
      var start = 0;
      while (start < bytes.length) {
        final end = bytes.indexOf(10, start);
        line.add(
            Uint8List.sublistView(bytes, start, end < 0 ? bytes.length : end));
        if (line.length > 90000) {
          throw const FormatException('Oversized transfer frame');
        }
        if (end < 0) break;
        yield base64Decode(ascii.decode(line.takeBytes()));
        start = end + 1;
      }
    }
  }

  Future<void> sendJson(Object value) => send(utf8.encode(jsonEncode(value)));

  Future<void> send(List<int> data) async {
    final box = await cipher.encrypt(data,
        secretKey: key, aad: utf8.encode('$sending/${written++}'));
    socket.writeln(base64Encode(box.concatenation()));
    await socket.flush().timeout(const Duration(seconds: 60));
  }

  Future<List<int>> receive() async {
    if (!await input.moveNext().timeout(const Duration(seconds: 60))) {
      throw const SocketException('Transfer interrupted.');
    }
    final box = SecretBox.fromConcatenation(input.current,
        nonceLength: 12, macLength: 16);
    return cipher.decrypt(box,
        secretKey: key, aad: utf8.encode('${!sending}/${read++}'));
  }

  Future<dynamic> readJson() async => jsonDecode(utf8.decode(await receive()));

  Future<void> receiveFile(File output, int remaining) async {
    if (remaining < 0) throw const FormatException('Invalid file size.');
    final file = await output.open(mode: FileMode.write);
    try {
      while (remaining > 0) {
        final bytes = await receive();
        if (bytes.isEmpty || bytes.length > remaining) {
          throw const FormatException('Invalid chunk.');
        }
        await file.writeFrom(bytes);
        remaining -= bytes.length;
      }
      await file.flush();
    } finally {
      await file.close();
    }
  }
}

class MigrationQrOffer {
  const MigrationQrOffer({
    required this.host,
    required this.port,
    required this.token,
    required this.issuedAt,
    required this.expiresAt,
  });

  final String host;
  final int port;
  final String token;
  final DateTime issuedAt;
  final DateTime expiresAt;
}
