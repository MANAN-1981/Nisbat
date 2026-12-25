import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:nisbat/data/local/hive_service.dart';
import 'package:nisbat/domain/entities/contact_model.dart';
import 'package:nisbat/domain/entities/message_model.dart';
import 'package:nisbat/features/chat/screens/chat_screen.dart';
import 'package:nisbat/features/chat/widget/media_message_bubble.dart';
import 'package:nisbat/features/chat/widget/message_bubble.dart';
import 'package:nisbat/features/pairing/screens/qr_display_screen.dart';
import 'package:nisbat/lock/lock_gate.dart';
import 'package:nisbat/lock/lock_screen.dart';
import 'package:nisbat/lock/lock_service.dart';
import 'package:nisbat/lock/secure_storage_service.dart';
import 'package:nisbat/services/p2p_service.dart';
import 'package:nisbat/services/peer_session.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

class _Chat extends ChangeNotifier implements P2PService {
  String? active;
  final seen = <String>{};
  int watches = 0;

  @override
  bool get isSendingMedia => false;

  @override
  Stream<bool> watchPeerViewingMyChat(String peerId) {
    watches++;
    return Stream.value(true);
  }

  @override
  Future<void> ensureConnected(
      String peerId, String remotePublicKeyBase64) async {}

  @override
  Future<void> setActiveChatPeer(String peerId) async => active = peerId;

  @override
  Future<void> clearActiveChatPeer({String? expectedPeerId}) async {
    if (active == expectedPeerId) active = null;
  }

  @override
  Future<void> markMessagesSeen(String peerId, Iterable<String> ids) async {
    expect(active, peerId);
    seen.addAll(ids);
  }

  void rebuild() => notifyListeners();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Pairing extends ChangeNotifier implements P2PService {
  final requests = <Completer<String>>[];

  @override
  String? myPeerId = PeerSession.peerIdFor('AliceTest');
  @override
  bool signedIn = false;
  @override
  String? acceptedInvite;

  @override
  Future<String> createPairingCode() {
    final result = Completer<String>();
    requests.add(result);
    return result.future;
  }

  void recover() {
    signedIn = true;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _screen(_Pairing service) => ChangeNotifierProvider<P2PService>.value(
      value: service,
      child:
          MaterialApp(theme: ThemeData.dark(), home: const QRDisplayScreen()),
    );

void main() {
  testWidgets('background lock covers a pushed chat until unlock',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/local_auth'),
        (_) async => null);
    FlutterSecureStorage.setMockInitialValues({});
    await SecureStorageService.instance.savePasscode('123456');
    final lock = LockService.instance;
    addTearDown(lock.lock);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const MaterialApp(
        home: LockGate(child: Scaffold(body: Text('Contacts')))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(LockScreen), findsOneWidget);
    Future<void> unlock() async {
      expect(await lock.authenticateWithPasscode('123456'), AuthResult.success);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }

    await unlock();
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Open chat')))));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 2));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(find.byType(LockScreen), findsOneWidget);
    expect(find.text('Open chat'), findsNothing);
    await unlock();
    expect(find.text('Open chat'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('outgoing text and media show pending, delivered and seen ticks',
      (tester) async {
    Future<void> show(String status,
        {bool media = false, bool mine = true}) async {
      final row = MessageModel(
          id: 'test',
          peerId: 'a',
          type: media ? 'video' : 'text',
          content: 'message',
          timestamp: 1,
          isMe: mine,
          status: status);
      await tester.pumpWidget(MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
              body: media
                  ? MediaMessageBubble(message: row)
                  : MessageBubble(message: row))));
    }

    for (final status in ['pending', 'sent']) {
      await show(status);
      expect(find.byIcon(Icons.done), findsOneWidget);
      expect(find.byTooltip('Waiting for delivery'), findsOneWidget);
    }
    for (final media in [false, true]) {
      await show('delivered', media: media);
      expect(
          tester.widget<Icon>(find.byIcon(Icons.done_all)).color, Colors.black);
      await show('read', media: media);
      expect(tester.widget<Icon>(find.byIcon(Icons.done_all)).color,
          const Color(0xff00843d));
      expect(find.byTooltip('Seen'), findsOneWidget);
      await show('read', media: media, mine: false);
      expect(find.byIcon(Icons.done_all), findsNothing);
    }
    await show('failed');
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
  });

  testWidgets(
      'only the visible, unlocked, foreground route publishes viewing and reads',
      (tester) async {
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final hive = HiveService.instance;
    final lock = LockService.instance.isLockedNotifier;
    final chat = _Chat();
    late Directory docs;
    await tester.runAsync(() async {
      docs = await Directory.systemTemp.createTemp('nisbat_ui_');
      messenger.setMockMethodCallHandler(paths, (_) async => docs.path);
      FlutterSecureStorage.setMockInitialValues({});
      await hive.init();
      for (var i = 0; i < 30; i++) {
        await hive.saveMessage(MessageModel(
            id: 'm$i',
            peerId: 'a',
            isMe: false,
            type: 'text',
            content: 'Message $i',
            timestamp: i + 1));
      }
    });
    addTearDown(() async {
      lock.value = true;
      messenger.setMockMethodCallHandler(paths, null);
      await Hive.close();
      await docs.delete(recursive: true);
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    lock.value = false;
    await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<HiveService>.value(value: hive),
          ChangeNotifierProvider<P2PService>.value(value: chat)
        ],
        child: MaterialApp(
            home: ChatScreen(
                contact: ContactModel(
                    peerId: 'a',
                    nickname: 'Alice',
                    publicKeyBase64: '',
                    lastSeen: 0)))));
    await tester.pumpAndSettle();
    expect(chat.active, 'a');
    expect(chat.seen, contains('m29'));
    expect(chat.seen, isNot(contains('m0')));
    chat.rebuild();
    await tester.pump();
    expect(chat.watches, 1);
    chat.seen.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    chat.rebuild();
    await tester.pump(P2PService.presenceHeartbeat);
    expect(chat.active, isNull);
    expect(chat.seen, isEmpty);
    lock.value = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(chat.active, isNull);
    expect(chat.seen, isEmpty);
    lock.value = false;
    await tester.pump();
    expect(chat.active, 'a');
    expect(chat.seen, contains('m29'));
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
        nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await tester.pumpAndSettle();
    chat.seen.clear();
    chat.rebuild();
    await tester.pump(P2PService.presenceHeartbeat);
    expect(chat.active, isNull);
    expect(chat.seen, isEmpty);
    nav.pop();
    await tester.pumpAndSettle();
    expect(chat.active, 'a');
    expect(chat.seen, contains('m29'));
    await tester.pumpWidget(const SizedBox());
    expect(chat.active, isNull);
    chat.dispose();
  });

  testWidgets('retry shows progress then a dark-on-white QR that expires',
      (tester) async {
    final service = _Pairing();
    await tester.pumpWidget(_screen(service));
    service.requests.single.completeError(TimeoutException('offline'));
    await tester.pumpAndSettle();
    expect(find.textContaining('internet connection'), findsOneWidget);
    expect(find.byType(QrImageView), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    service.recover();
    expect(service.requests, hasLength(2));
    const code = '00000000-0000-4000-8000-000000000001';
    service.requests.last.complete('NISBAT:2|${service.myPeerId}|$code');
    await tester.pumpAndSettle();
    final image = tester.widget<QrImageView>(find.byType(QrImageView));
    expect(image.backgroundColor, Colors.white);
    expect(image.dataModuleStyle.color, Colors.black);
    await tester.pump(const Duration(minutes: 5));
    expect(find.byType(QrImageView), findsNothing);
    await tester.tap(find.text('Refresh QR'));
    await tester.pump();
    expect(service.requests, hasLength(3));
    service.requests.last.completeError(TimeoutException('offline'));
    await tester.pumpAndSettle();
    expect(find.textContaining('internet connection'), findsOneWidget);
  });

  testWidgets('background sign-in recovery refreshes a failed profile once',
      (tester) async {
    final service = _Pairing();
    await tester.pumpWidget(_screen(service));
    service.requests.single.completeError(TimeoutException('offline'));
    await tester.pumpAndSettle();
    service.recover();
    service.recover();
    expect(service.requests, hasLength(2));
    const code = '00000000-0000-4000-8000-000000000002';
    service.requests.last.complete('NISBAT:2|${service.myPeerId}|$code');
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsOneWidget);
    service.acceptedInvite = code;
    service.recover();
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('Paired.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    service.recover();
    expect(service.requests, hasLength(2));
  });
}
