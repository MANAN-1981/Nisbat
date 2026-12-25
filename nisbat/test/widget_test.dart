import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nisbat/features/pairing/screens/qr_display_screen.dart';
import 'package:nisbat/services/p2p_service.dart';
import 'package:nisbat/services/peer_session.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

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
