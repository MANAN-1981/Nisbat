import 'dart:async';

import 'package:cryptography/cryptography.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'core/theme/app_theme.dart';
import 'crypto/identity_manager.dart';
import 'crypto/secure_storage_service.dart';
import 'data/local/hive_service.dart';
import 'data/local/attachment_store.dart';
import 'domain/entities/contact_model.dart';
import 'features/auth/screens/setup_screen.dart';
import 'features/chat/screens/chat_screen.dart';
import 'features/contacts/screens/home_screen.dart';
import 'firebase_options.dart';
import 'lock/lock_gate.dart';
import 'lock/lock_service.dart';
import 'services/migration_service.dart';
import 'services/notification_service.dart';
import 'services/p2p_service.dart';
import 'services/peer_session.dart';

final GlobalKey<NavigatorState> _appNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  await runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();

    FlutterError.onError = (FlutterErrorDetails details) {
      final Object exception = details.exception;
      if (exception is PlatformException &&
          exception.code == 'MOBILE_SCANNER_BARCODE_ERROR') {
        debugPrint('ML Kit barcode error (non-fatal): ${exception.message}');
        return;
      }
      FlutterError.presentError(details);
    };

    await LockService.instance.initialize();
    await AttachmentStore.clearPlayback();

    // Initialize Firebase
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );

    final notificationService = NotificationService.instance;
    try {
      await notificationService
          .initialize()
          .timeout(const Duration(seconds: 15));
    } catch (error) {
      debugPrint('Push initialization unavailable: $error');
    }

    final hiveService = HiveService.instance;
    try {
      await hiveService.init();
    } catch (_) {
      runApp(const MaterialApp(
        home: Scaffold(
          body: SafeArea(
              child: Center(
                  child: Padding(
            padding: EdgeInsets.all(24),
            child: Text('Nisbat could not open your encrypted history. '
                'Unlock the device, check free storage and reopen the latest version. '
                'Do not clear app data or uninstall Nisbat.'),
          ))),
        ),
      ));
      return;
    }

    final identityManager = IdentityManager.instance;
    final keyPair = await identityManager.getOrCreateIdentity();

    final session = PeerSession();
    final p2pService = P2PService(hiveService: hiveService, session: session);
    await p2pService.initialize(keyPair);
    if (p2pService.myPeerId != null && p2pService.myPeerId!.isNotEmpty) {
      unawaited(session.ready
          .then((_) =>
              notificationService.registerDeviceForPeer(p2pService.myPeerId!))
          .catchError(
              (Object error) => debugPrint('Push token unavailable: $error')));
    }

    runApp(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<P2PService>.value(value: p2pService),
          Provider<HiveService>.value(value: hiveService),
          Provider<MigrationService>.value(value: MigrationService.instance),
        ],
        child: NisbatApp(
          keyPairFuture: Future<KeyPair>.value(keyPair),
        ),
      ),
    );
  }, (error, stack) {
    if (error is PlatformException &&
        error.code == 'MOBILE_SCANNER_BARCODE_ERROR') {
      debugPrint(
          'ML Kit barcode async zone error (non-fatal): ${error.message}');
      return;
    }
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        context: ErrorDescription('uncaught async error in app zone'),
      ),
    );
  });
}

class NisbatApp extends StatefulWidget {
  const NisbatApp({super.key, required this.keyPairFuture});

  final Future<KeyPair> keyPairFuture;

  @override
  State<NisbatApp> createState() => _NisbatAppState();
}

class _NisbatAppState extends State<NisbatApp> {
  @override
  void initState() {
    super.initState();
    NotificationService.instance.setOnChatNotificationTap((peerId, messageId) {
      unawaited(_openChatFromNotification(peerId, messageId: messageId));
    });
  }

  Future<void> _openChatFromNotification(String peerId,
      {String? messageId}) async {
    final trimmedPeerId = peerId.trim();
    if (trimmedPeerId.isEmpty) {
      return;
    }

    await _waitUntilUnlocked();
    final nav = await _waitForNavigator();
    if (LockService.instance.isLocked || nav == null || !mounted) {
      return;
    }

    final hive = HiveService.instance;
    ContactModel? contact = hive.findContactByPeerId(trimmedPeerId);
    if (contact == null) {
      final shortId = trimmedPeerId.length >= 6
          ? trimmedPeerId.substring(0, 6)
          : trimmedPeerId;
      contact = ContactModel(
        peerId: trimmedPeerId,
        publicKeyBase64: '',
        nickname: 'Contact $shortId',
        lastSeen: DateTime.now().millisecondsSinceEpoch,
      );
      await hive.saveContact(contact);
    }

    nav.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            ChatScreen(contact: contact!, initialMessageId: messageId),
      ),
    );
  }

  Future<void> _waitUntilUnlocked() async {
    if (!LockService.instance.isLocked) {
      return;
    }

    final completer = Completer<void>();
    late VoidCallback listener;
    listener = () {
      if (!LockService.instance.isLocked && !completer.isCompleted) {
        LockService.instance.isLockedNotifier.removeListener(listener);
        completer.complete();
      }
    };

    LockService.instance.isLockedNotifier.addListener(listener);
    try {
      await completer.future.timeout(const Duration(minutes: 2));
    } catch (_) {
      // Ignore timeout; app stays on current screen.
    } finally {
      LockService.instance.isLockedNotifier.removeListener(listener);
    }
  }

  Future<NavigatorState?> _waitForNavigator() async {
    for (var i = 0; i < 15; i++) {
      final nav = _appNavigatorKey.currentState;
      if (nav != null) {
        return nav;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return _appNavigatorKey.currentState;
  }

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        return MaterialApp(
          navigatorKey: _appNavigatorKey,
          debugShowCheckedModeBanner: false,
          title: 'Nisbat',
          theme: AppTheme.lightTheme(lightDynamic),
          darkTheme: AppTheme.darkTheme(darkDynamic),
          themeMode: ThemeMode.system,
          home: LockGate(
            child: BootstrapScreen(keyPairFuture: widget.keyPairFuture),
          ),
        );
      },
    );
  }
}

class BootstrapScreen extends StatelessWidget {
  const BootstrapScreen({super.key, required this.keyPairFuture});

  final Future<KeyPair> keyPairFuture;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: SecureStorageService.instance.readKey('ed25519_private'),
      builder: (context, snapshot) {
        if (!snapshot.hasData &&
            snapshot.connectionState != ConnectionState.done) {
          return const Scaffold(
              body: Center(child: CircularProgressIndicator()));
        }

        final hasIdentity = (snapshot.data ?? '').isNotEmpty;

        if (!hasIdentity) {
          return SetupScreen(
            onGenerateIdentity: () async {
              await IdentityManager.instance.getOrCreateIdentity();
              if (!context.mounted) {
                return;
              }
              Navigator.of(context).pushReplacement(
                MaterialPageRoute<void>(builder: (_) => const HomeScreen()),
              );
            },
          );
        }

        return FutureBuilder<KeyPair>(
          future: keyPairFuture,
          builder: (context, keyPairSnapshot) {
            if (!keyPairSnapshot.hasData) {
              return const Scaffold(
                  body: Center(child: CircularProgressIndicator()));
            }
            return const HomeScreen();
          },
        );
      },
    );
  }
}
