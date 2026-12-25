# Optional and legacy Firebase functions

For the default Spark setup, follow [Android and Firebase setup](../../docs/setup.md#connect-your-own-backend). Deploy only anonymous authentication and Firestore rules. Leave the functions in this directory undeployed. QR pairing, signaling and encrypted text relay work without a function endpoint.

## Services

- `peerLogin` is the legacy custom-token endpoint. The current app uses anonymous Firebase Authentication. The [current policy](../firestore.rules) requires an anonymous provider and derives the peer ID from its UID.
- `sendWakeupPush` is an optional Firebase Cloud Messaging sender. It reads a device token and processes `fcm_wakeup_queue` events containing routing metadata. The default build disables push wakeups. The `ENABLE_PUSH_WAKEUPS` Dart flag alone cannot provide a sender. Deploying Cloud Functions requires separate billing setup.

## Local checks

From the Flutter project directory use Node 22 for the functions and Java 21 for the Firestore emulator. Switch to Node 24.12 or newer for the rules test dependencies. The PowerShell harness starts the emulator on a loopback port with a demo project and stops it on completion.

```powershell
npm --prefix functions ci --ignore-scripts --no-audit
node --test rules-test/functions.test.js
# Switch to Node 24.12+ for the emulator test client.
npm --prefix rules-test ci --ignore-scripts --no-audit
./rules-test/run.ps1 -EmulatorJar ../.dist/firestore-1.20.2.jar
```

The JAR path is local to the review workstation. On another machine use the Firestore emulator JAR from the Firebase CLI cache.

For an upgrade, run the [two-phone check](../../docs/setup.md#two-phone-check). Updating the app or rules leaves any existing deployed functions and legacy records in place. Review their access and retention separately.
