# Set up Nisbat for Android

Start in the [Flutter project](../nisbat). The root contains the project documentation and signing tools. No production backend access or signing keys are included.

## Prerequisites

| Tool | Version used here | Purpose |
| --- | --- | --- |
| Flutter and Dart | Flutter 3.41.4 with Dart 3.11.1 | The checked-in lockfile requires Flutter 3.38.4 or newer and Dart 3.10.3 or newer within 3.x. |
| Android SDK | Platform 36, Build Tools 36.1.0 | Compile, inspect and sign the APK. Android 7.0 (API 24) is the minimum in the verified build. |
| Java | JDK 21 | Android build and Firestore emulator. The app targets Java 17 bytecode. |
| Node.js and npm | Node 24.12+ | Local tests and Firebase CLI |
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

The placeholder throws if the app tries to initialize Firebase. The function tests use mock services. For the policy tests, install the Firestore emulator with the Firebase CLI or use the checksum-verified download in [CI](../.github/workflows/checks.yml). Pass the actual JAR path to the harness.

```powershell
firebase setup:emulators:firestore
$jar = Get-ChildItem "$HOME/.cache/firebase/emulators/cloud-firestore-emulator-v*.jar" |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
./rules-test/run.ps1 -EmulatorJar $jar.FullName
```

The harness runs on loopback with synthetic peer IDs in `demo-nisbat`. If the emulator cache is customized, supply its path directly.

For [optional push notifications](../nisbat/functions/README.md), also run the Realtime Database emulator checks. The Android default uses local alerts only. Every build shares the 50-alert daily limit across conversations for each recipient.

## Connect your own backend

1. Use a dedicated Firebase project on the Spark plan. Initialize Authentication and create the default Cloud Firestore database in production mode. Pairing and chat use anonymous sign-in and Firestore within the free quotas. They require neither billing nor a Cloud Functions deployment.
2. Install the Firebase and FlutterFire CLIs, sign in and configure Android. Use an app registered as `com.example.nisbat` for the current source. For a separately distributed fork, use your own Android application ID and matching Firebase registration. Update the package check in your release tooling too.
3. Copy the backend configuration template **only when the local file is absent**. Replace the test placeholder when FlutterFire prompts you.

```powershell
firebase login
if (!(Test-Path firebase.json)) {
    Copy-Item firebase.example.json firebase.json
}
$project = 'your-firebase-project-id'
flutterfire configure --project=$project --platforms=android --android-package-name=com.example.nisbat --out=lib/firebase_options.dart
```

4. Check that `android/app/google-services.json` and `lib/firebase_options.dart` belong to the same project. If necessary, download the Android configuration from your project's Firebase console. Compare `firebase.json` with [firebase.example.json](../nisbat/firebase.example.json). Keep its `auth` and `firestore` settings when merging with existing configuration.

   [firestore.indexes.json](../nisbat/firestore.indexes.json) exempts unqueried relay payloads, SDP and ICE text from indexing. Merge these field overrides with existing project indexes and review unrelated collection groups before deployment. Keep the indexes on inbox creation time and room recipient ID. Deploying rules alone does not apply index overrides.

5. Review [firestore.rules](../nisbat/firestore.rules) and deploy anonymous authentication and the rules to your dedicated staging project. Back up any existing settings and merge unrelated rules first. A rules deployment replaces the active policy for the database. In PowerShell, quote the comma-separated targets.

```powershell
firebase deploy --only "auth,firestore:rules" --project $project
flutter devices
flutter run
```

Confirm **Authentication → Sign-in method → Anonymous** is enabled and that the published Firestore rules match the reviewed file. Keep project-specific configuration, signing files and build products out of Git.

## Two-phone check

- Install the same staging build on two phones. Set up distinct profiles and grant camera and notification permissions.
- On phone A, open **Profile** and show a fresh contact QR. Scan it from **Chats** on phone B within five minutes. Confirm both phones show the expected contact. Check that used, replaced and expired invitations fail.
- Open the same chat on both phones and check for green dots. Disable the internet on B while the chat is open. Immediately send several texts from A. Check for one tick per text and a red dot on A within about ten seconds of the last heartbeat.
- Leave B on the chat list and reconnect it. Check that each text appears once and A shows two black ticks. Open the conversation on B and check for two green ticks only on messages shown there. Lock B, send another text, then unlock and check the transition again. Restart A and verify the ticks persist.
- Send a small image and a short video. Both phones need a live data channel. Restart the sender while work is pending and confirm the queue recovers.
- Reopen the recipient app to check queued delivery. Automatic background push is off by default. Verify revocation after removing a test contact.
- Test migration only with disposable profiles on a trusted local network. Verify the imported history before discarding the original.

## Diagnose common problems

| Symptom | What to check |
| --- | --- |
| Firebase options error | Replace the test placeholder with the output of FlutterFire configuration. |
| Pairing unavailable | Confirm internet access, the same Firebase project on both phones, Anonymous sign-in, Firestore rules and available quota. Retry from Profile. |
| QR rejected | Both phones need the new pairing format. Show a fresh contact QR and scan it once within five minutes on the other phone. A migration QR serves a different purpose. |
| Text works but media stays queued | Check the WebRTC channel, camera or file access, device storage and NAT traversal. Try the same Wi-Fi network first. |
| No offline alert | The default setup has no background push sender. Reopen Nisbat online to fetch pending messages. Check Android notification permission for local alerts. |
| History will not open | Preserve app data. Check available storage, unlock the device and use a compatible app version. |
| Android rejects an update | Check the application ID, version code and signing certificate. Back up data before changing installations. |

STUN is enabled by default. For controlled testing the client reads `ENABLE_TURN`, `TURN_USER` and `TURN_PASS` via Dart compile-time settings and has a specific TURN host list in [P2PService](../nisbat/lib/services/p2p_service.dart). Compile-time strings are extractable. Use short-lived credentials and adapt the configuration to your own provider.

## Build an independent release

Use [Android's signing guide](https://developer.android.com/studio/publish/app-signing) to create and back up your own release keystore. Copy `android/key.properties.example` to the ignored `android/key.properties` and configure the four required values locally. An absolute path with forward slashes avoids Windows escaping issues. Protect the file and never commit it. Keep the same key for updates.

```powershell
flutter build apk --release --target-platform android-arm,android-arm64
```

The result is `build/app/outputs/flutter-apk/app-release.apk`. Compare its signing certificate with the certificate from your own keystore using [apksigner](https://developer.android.com/tools/apksigner). The [maintainer signing workflow](../MOBILE_RELEASE_GUIDE.md) is specific to the original Windows release account.
