# Set up Nisbat for Android

Start in the [Flutter project](../nisbat). The root contains the project documentation and signing tools. No production backend access or signing keys are included.

## Prerequisites

| Tool | Version used here | Purpose |
| --- | --- | --- |
| Flutter and Dart | Flutter 3.41.4 with Dart 3.11.1 | The checked-in lockfile requires Flutter 3.38.4 or newer and Dart 3.10.3 or newer within 3.x. |
| Android SDK | Platform 36, Build Tools 36.1.0 | Compile, inspect and sign the APK. Android 7.0 (API 24) is the minimum in the verified build. |
| Java | JDK 21 | Android build and Firestore emulator. The app targets Java 17 bytecode. |
| Node.js and npm | Node 22 for deployed functions, Node 24.12+ for the rules tests | The two lockfiles have different runtime requirements. |
| Firebase CLI and FlutterFire CLI | See [Firebase's Flutter setup](https://firebase.google.com/docs/flutter/setup) | Configure your own Android app and backend |
| PowerShell | 7 | Emulator harness and Windows release tools |

Run `flutter doctor` first. From the repository root, change into `nisbat`. Commands below assume this working directory and PowerShell.

## Run local tests without Firebase credentials

```powershell
flutter pub get
if (!(Test-Path lib/firebase_options.dart)) {
    Copy-Item tool/firebase_options.dart.example lib/firebase_options.dart
}
flutter analyze --no-pub lib test
flutter test --no-pub
node --test rules-test/functions.test.js
npm --prefix rules-test ci --ignore-scripts --no-audit
```

The placeholder throws if the app tries to initialize Firebase. The function tests use mock services. Use Node 24.12 or newer for the local checks above and Node 22 for the functions deployment. For the policy tests, install the Firestore emulator with the Firebase CLI or use the checksum-verified download in [CI](../.github/workflows/checks.yml). Pass the actual JAR path to the harness.

```powershell
firebase setup:emulators:firestore
$jar = Get-ChildItem "$HOME/.cache/firebase/emulators/cloud-firestore-emulator-v*.jar" |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
./rules-test/run.ps1 -EmulatorJar $jar.FullName
```

The harness runs on loopback with synthetic peer IDs in `demo-nisbat`. If the emulator cache is customized, supply its path directly.

## Connect your own backend

1. Use a dedicated Firebase project. Create a Firestore database, configure Firebase Authentication and Cloud Messaging, and review the [requirements for deploying Cloud Functions](https://firebase.google.com/docs/functions/get-started). Cloud deployments can incur charges.
2. Install the Firebase and FlutterFire CLIs, sign in and configure Android. Use an app registered as `com.example.nisbat` for the current source. For a separately distributed fork, use your own Android application ID and matching Firebase registration. Update the package check in your release tooling too.
3. Copy the backend configuration template **only when the local file is absent**. Replace the test placeholder when FlutterFire prompts you.

```powershell
firebase login
if (!(Test-Path firebase.json)) {
    Copy-Item firebase.example.json firebase.json
}
$project = 'your-firebase-project-id'
flutterfire configure --project=$project --platforms=android --android-package-name=com.example.nisbat --out=lib/firebase_options.dart
npm --prefix functions ci
```

Check that `android/app/google-services.json` and `lib/firebase_options.dart` exist and belong to the same Firebase project. If necessary, download the Android configuration from your project's Firebase console. Preserve the Firestore and Functions sections in `firebase.json` after configuration.

4. Review [service permissions and rollout](../nisbat/functions/README.md). The mobile app calls `peerLogin` in `us-central1`. The runtime identity needs custom-token signing permission and the backend operations described in that guide.
5. Only on a **dedicated staging project** after reviewing the policy, deploy both functions and the rules. Deploying these rules to a shared project can change access for its other apps.

```powershell
firebase deploy --project $project --only "functions,firestore:rules"
flutter devices
flutter run
```

No production credentials are required for development. The Firebase configuration, signing files, build products and local IDE settings are ignored by Git.

## Two-phone check

- Install the same staging build on two phones. Set up distinct profiles and grant camera and notification permissions.
- Show a contact QR on one phone and scan it on the other within five minutes. Confirm each phone shows the expected contact.
- Exchange text in both directions. Disconnect one phone, send another message, reconnect and confirm a single copy and the expected receipt.
- Send a small image and a short video. Both phones need a live data channel. Restart the sender while work is pending and confirm the queue recovers.
- Background the recipient and confirm that tapping a wakeup opens the right chat. Verify revocation after removing a test contact.
- Test migration only with disposable profiles on a trusted local network. Verify the imported history before discarding the original.

## Diagnose common problems

| Symptom | What to check |
| --- | --- |
| Firebase options error | Replace the test placeholder with the output of FlutterFire configuration. |
| Pairing or sign-in stalls | Confirm the project and region, deployed functions, phone clock, invite lifetime and authentication permissions. |
| Text works but media stays queued | Check the WebRTC channel, camera or file access, device storage and NAT traversal. Try the same Wi-Fi network first. |
| No offline alert | Verify notification permission, FCM registration, the wakeup trigger and device background restrictions. |
| History will not open | Preserve app data. Check available storage, unlock the device and use a compatible app version. |
| Android rejects an update | Check the application ID, version code and signing certificate. Back up data before changing installations. |

STUN is enabled by default. For controlled testing the client reads `ENABLE_TURN`, `TURN_USER` and `TURN_PASS` via Dart compile-time settings and has a specific TURN host list in [P2PService](../nisbat/lib/services/p2p_service.dart). Compile-time strings are extractable. Use short-lived credentials and adapt the configuration to your own provider.

## Build an independent release

Use [Android's signing guide](https://developer.android.com/studio/publish/app-signing) to create and back up your own release keystore. Copy `android/key.properties.example` to the ignored `android/key.properties` and configure the four required values locally. An absolute path with forward slashes avoids Windows escaping issues. Protect the file and never commit it. Keep the same key for updates.

```powershell
flutter build apk --release --target-platform android-arm,android-arm64
```

The result is `build/app/outputs/flutter-apk/app-release.apk`. Compare its signing certificate with the certificate from your own keystore using [apksigner](https://developer.android.com/tools/apksigner). The [maintainer signing workflow](../MOBILE_RELEASE_GUIDE.md) is specific to the original Windows release account.
