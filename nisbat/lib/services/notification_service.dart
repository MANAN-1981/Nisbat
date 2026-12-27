import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../crypto/secure_storage_service.dart';
import '../data/local/hive_service.dart';
import '../domain/entities/notification_payload.dart';
import '../firebase_options.dart';
import 'notification_quota.dart';
import 'peer_session.dart';

const AndroidNotificationChannel _backgroundChannel =
    AndroidNotificationChannel(
  'nisbat_messages',
  'Nisbat Messages',
  description: 'Message notifications for Nisbat',
  importance: Importance.high,
);

final FlutterLocalNotificationsPlugin _backgroundLocalNotifications =
    FlutterLocalNotificationsPlugin();

Future<bool> _allowAlert(NotificationPayload payload,
    [RemoteMessage? push]) async {
  try {
    if (push != null && !NotificationService.pushWakeups) return false;
    final storage = SecureStorageService.instance;
    final String? recipient;
    if (storage.requiresPairing && push != null) {
      recipient = await storage.readKey('push_route');
    } else {
      final user = PeerSession.currentUser;
      if (user == null || !user.isAnonymous || user.uid.isEmpty) return false;
      recipient = PeerSession.peerIdFor(user.uid);
      if (!NotificationService.pushWakeups) {
        // A user-adjustable clock must never grant a fresh day's allowance.
        var issued = (await user.getIdTokenResult()).issuedAtTime;
        if (issued == null ||
            notificationDay(issued) != notificationDay(DateTime.now())) {
          issued = (await user.getIdTokenResult(true)).issuedAtTime;
        }
        if (issued == null) return false;
        final trusted = issued;
        return await reserveNotification(recipient, payload,
            now: () => trusted);
      }
    }
    if (recipient == null) return false;
    if (push != null) {
      final day = push.data['day'];
      if (day is! String || push.data['recipientPeerId'] != recipient) {
        return false;
      }
      var current = DateTime.now();
      if (day != notificationDay(current)) {
        // Distinguish a delayed push from an incorrect device date.
        await PeerSession.initializeProfile();
        final issued = (await PeerSession.currentUser?.getIdTokenResult(true))
            ?.issuedAtTime;
        if (issued == null) return false;
        current = issued;
      }
      // This push already holds a server reservation.
      return await reserveNotification(recipient, payload,
          push: push, now: () => current, reserveOnServer: () async => day);
    }
    return await reserveNotification(recipient, payload,
        reserveOnServer: () => NotificationService._postWakeup(recipient!, {
              'senderPeerId': payload.senderId,
              'messageId': payload.messageId,
            }));
  } on Exception {
    return false;
  }
}

Future<void> _showBackgroundLocalNotification(RemoteMessage message) async {
  const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
  const initSettings = InitializationSettings(
      android: androidInit, iOS: DarwinInitializationSettings());
  await _backgroundLocalNotifications.initialize(initSettings);

  final androidPlatform =
      _backgroundLocalNotifications.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
  await androidPlatform?.createNotificationChannel(_backgroundChannel);

  final payload = NotificationPayload.fromData(message.data);
  if (!await _allowAlert(payload, message)) return;

  await _backgroundLocalNotifications.show(
    payload.notificationId,
    'Nisbat',
    'You have a new message',
    const NotificationDetails(
      android: AndroidNotificationDetails(
        'nisbat_messages',
        'Nisbat Messages',
        channelDescription: 'Message notifications for Nisbat',
        importance: Importance.high,
        priority: Priority.high,
        onlyAlertOnce: true,
      ),
    ),
    payload: jsonEncode(payload.toMap()),
  );
}

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (_) {
    // Already initialized in background isolate.
  }

  await SecureStorageService.instance.loadProfile();
  await _showBackgroundLocalNotification(message);
}

@pragma('vm:entry-point')
void notificationTapBackgroundHandler(NotificationResponse response) {
  debugPrint('Notification tapped in background');
}

class NotificationService {
  static const pushWakeups = bool.fromEnvironment('ENABLE_PUSH_WAKEUPS');
  NotificationService._();

  static final NotificationService instance = NotificationService._();

  static const AndroidNotificationChannel _defaultChannel =
      AndroidNotificationChannel(
    'nisbat_messages',
    'Nisbat Messages',
    description: 'Message notifications for Nisbat',
    importance: Importance.high,
  );

  FirebaseMessaging get _messaging => FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;
  String? _peerId;
  String? visibleChat;
  StreamSubscription<String>? _tokenRefreshSub;
  void Function(String peerId, String? messageId)? _onChatNotificationTap;
  final List<NotificationPayload> _pendingTappedPayloads =
      <NotificationPayload>[];

  void setOnChatNotificationTap(
      void Function(String peerId, String? messageId) handler) {
    _onChatNotificationTap = handler;
    if (_pendingTappedPayloads.isEmpty) {
      return;
    }
    final pending = List<NotificationPayload>.from(_pendingTappedPayloads);
    _pendingTappedPayloads.clear();
    for (final payload in pending) {
      handler(payload.senderId,
          payload.messageId.isEmpty ? null : payload.messageId);
    }
  }

  Future<void> initialize() async {
    if (_initialized) {
      return;
    }

    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const initSettings = InitializationSettings(
        android: androidInit, iOS: DarwinInitializationSettings());
    await _localNotifications.initialize(
      initSettings,
      onDidReceiveNotificationResponse: _handleLocalNotificationTap,
      onDidReceiveBackgroundNotificationResponse:
          notificationTapBackgroundHandler,
    );

    final androidPlatform =
        _localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlatform?.createNotificationChannel(_defaultChannel);

    await _messaging.requestPermission(alert: true, badge: true, sound: true);
    await _messaging.setForegroundNotificationPresentationOptions(
      alert: true,
      badge: true,
      sound: true,
    );

    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      _showForegroundNotification(message);
    });

    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      _handleRemoteNotificationTap(message);
    });

    final initialRemoteMessage = await _messaging.getInitialMessage();
    if (initialRemoteMessage != null) {
      _handleRemoteNotificationTap(initialRemoteMessage);
    }

    final launchDetails =
        await _localNotifications.getNotificationAppLaunchDetails();
    if (launchDetails?.didNotificationLaunchApp ?? false) {
      final response = launchDetails!.notificationResponse;
      final payload = response?.payload;
      final parsed = _parsePayloadFromRaw(payload);
      if (parsed != null && parsed.senderId.trim().isNotEmpty) {
        _emitNotificationTap(parsed);
      }
    }

    _tokenRefreshSub?.cancel();
    _tokenRefreshSub = _messaging.onTokenRefresh.listen((token) async {
      await _saveToken(token).catchError(
          (Object error) => debugPrint('Token registration failed: $error'));
    });

    _initialized = true;
  }

  Future<void> registerDeviceForPeer(String peerId) async {
    final storage = SecureStorageService.instance;
    if (storage.requiresPairing &&
        await storage.readKey('push_route') != peerId) {
      await _messaging.deleteToken();
      await storage.writeKey('push_route', peerId);
    }
    _peerId = peerId.trim();
    if (_peerId == null || _peerId!.isEmpty) {
      return;
    }

    final token = await _messaging.getToken();
    if (token != null && token.isNotEmpty) {
      await _saveToken(token);
    }
  }

  Future<void> showDirectMessageNotification({
    required String peerId,
    required String body,
    String? messageId,
  }) async {
    final trimmed = body.trim();
    if (!_initialized || trimmed.isEmpty || visibleChat == peerId) {
      return;
    }

    final resolvedName = HiveService.instance.resolveDisplayNameForPeer(peerId);

    final payload = NotificationPayload(
      type: NotificationType.directMessage,
      senderId: peerId,
      messageId: messageId ?? '',
      createdAt: DateTime.now(),
    );
    if (!await _allowAlert(payload)) return;
    if (visibleChat == peerId) return;

    await _localNotifications.show(
      payload.notificationId,
      resolvedName,
      'You have a new message',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'nisbat_messages',
          'Nisbat Messages',
          channelDescription: 'Message notifications for Nisbat',
          importance: Importance.high,
          priority: Priority.high,
          onlyAlertOnce: true,
        ),
      ),
      payload: jsonEncode(payload.toMap()),
    );
  }

  Future<void> enqueueOfflineWakeup({
    required String recipientPeerId,
    required String senderPeerId,
    required String messageId,
  }) async {
    final recipient = recipientPeerId.trim();
    final sender = senderPeerId.trim();
    if (!pushWakeups ||
        recipient.isEmpty ||
        sender.isEmpty ||
        recipient == sender) {
      return;
    }

    try {
      await _postWakeup(sender, {
        'recipientPeerId': recipient,
        'messageId': messageId,
      });
    } on Exception {
      debugPrint('Wakeup unavailable');
    }
  }

  static Future<String?> _postWakeup(
      String peerId, Map<String, String> data) async {
    final user = PeerSession.currentUser;
    if (user == null ||
        !user.isAnonymous ||
        PeerSession.peerIdFor(user.uid) != peerId) {
      throw const FormatException('Invalid notification route');
    }
    final idToken =
        await user.getIdToken().timeout(const Duration(seconds: 10));
    if (idToken == null || idToken.isEmpty) {
      throw const FormatException('Missing notification credentials');
    }
    final project = Firebase.app().options.projectId;
    final url = Uri.https('us-central1-$project.cloudfunctions.net', '/wakeup');
    const timeout = Duration(seconds: 15);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(url).timeout(timeout);
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $idToken');
      request.write(jsonEncode(data));
      final response = await request.close().timeout(timeout);
      await response.drain<void>().timeout(timeout);
      if (response.statusCode != HttpStatus.noContent) {
        throw HttpException(
            'Notification service returned ${response.statusCode}');
      }
      return response.headers.value('X-Nisbat-Alert-Day');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    if (!_forCurrentProfile(message)) return;
    final payload = NotificationPayload.fromData(
      message.data.map((key, value) => MapEntry(key.toString(), value)),
    );
    final senderId = payload.senderId;
    // A direct message may be saved while its push reservation is in flight.
    // The shared display marker distinguishes saved messages from shown alerts.
    if (senderId == visibleChat) return;
    if (!await _allowAlert(payload, message)) return;
    final title = senderId.isEmpty
        ? 'Nisbat'
        : HiveService.instance.resolveDisplayNameForPeer(senderId);

    await _localNotifications.show(
      payload.notificationId,
      title,
      'You have a new message',
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'nisbat_messages',
          'Nisbat Messages',
          channelDescription: 'Message notifications for Nisbat',
          importance: Importance.high,
          priority: Priority.high,
          onlyAlertOnce: true,
        ),
      ),
      payload: jsonEncode(payload.toMap()),
    );
  }

  void _handleLocalNotificationTap(NotificationResponse response) {
    final payload = _parsePayloadFromRaw(response.payload);
    if (payload != null && payload.senderId.trim().isNotEmpty) {
      _emitNotificationTap(payload);
    }
  }

  bool _forCurrentProfile(RemoteMessage message) =>
      !SecureStorageService.instance.requiresPairing ||
      (_peerId != null && _peerId == message.data['recipientPeerId']);

  void _handleRemoteNotificationTap(RemoteMessage message) {
    if (!_forCurrentProfile(message)) return;
    final payload = NotificationPayload.fromData(
      message.data.map((key, value) => MapEntry(key.toString(), value)),
    );
    if (payload.senderId.trim().isEmpty) {
      return;
    }
    _emitNotificationTap(payload);
  }

  void _emitNotificationTap(NotificationPayload payload) {
    final trimmed = payload.senderId.trim();
    if (trimmed.isEmpty) {
      return;
    }
    final handler = _onChatNotificationTap;
    if (handler != null) {
      handler(trimmed, payload.messageId.isEmpty ? null : payload.messageId);
      return;
    }
    _pendingTappedPayloads.add(payload);
  }

  NotificationPayload? _parsePayloadFromRaw(String? payload) {
    final raw = payload?.trim() ?? '';
    if (raw.isEmpty) {
      return null;
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return NotificationPayload.fromData(
          decoded.map((key, value) => MapEntry(key.toString(), value)),
        );
      }
    } catch (_) {
      return NotificationPayload(
        type: NotificationType.directMessage,
        senderId: raw,
        messageId: '',
      );
    }

    return null;
  }

  Future<void> _saveToken(String token) async {
    final peerId = _peerId;
    if (!pushWakeups || peerId == null || peerId.isEmpty || token.isEmpty) {
      return;
    }

    // Register once a day or on rotation, even if the app restarts repeatedly.
    final storage = SecureStorageService.instance;
    final today = notificationDay(DateTime.now());
    final stamp =
        sha256.convert(utf8.encode('$peerId/$token/$today')).toString();
    if (await storage.readKey('push_registration') == stamp) return;
    await _postWakeup(peerId, {'token': token});
    await storage.writeKey('push_registration', stamp);
  }

  Future<void> dispose() async {
    await _tokenRefreshSub?.cancel();
  }
}
