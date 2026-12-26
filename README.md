<p align="center">
  <img src="nisbat/assets/icons/logo.png" width="140" alt="Nisbat carrier pigeon wearing a top hat">
</p>

<h1 align="center">Nisbat</h1>

<p align="center"><strong>One-to-one Android messaging with QR pairing, encrypted chat and direct media transfer.</strong></p>

<p align="center">
  <a href="https://github.com/MANAN-1981/Nisbat/releases/latest/download/Nisbat.apk"><img src="https://img.shields.io/badge/Download_latest_APK-166534?style=for-the-badge&amp;logo=android&amp;logoColor=white" height="40" alt="Download latest APK"></a><br>
  Production signed · Android 7.0+ · ARM64 and ARMv7<br>
  <a href="#install-on-android">Installation instructions</a> · <a href="https://github.com/MANAN-1981/Nisbat/releases/latest">Release notes and SHA-256</a>
</p>

<p align="center">
  <a href="https://github.com/MANAN-1981/Nisbat/actions/workflows/checks.yml"><img alt="Checks" src="https://github.com/MANAN-1981/Nisbat/actions/workflows/checks.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-166534"></a>
  <img alt="Android 7.0 and up" src="https://img.shields.io/badge/Android-7.0%2B-236541">
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.41.4-02569B">
</p>

<p align="center">
  <a href="docs/setup.md">Build it</a> · <a href="docs/architecture.md">How it works</a> · <a href="nisbat/DATABASE.md">Data model</a> · <a href="SECURITY.md">Security</a> · <a href="CONTRIBUTING.md">Contribute</a>
</p>

Nisbat gives each phone its own identity. Two people pair by scanning a QR invitation. They can then exchange text, images and videos, see delivery receipts, and move a conversation history to a replacement phone.

**Does chat need Firebase?** This client uses Firebase Authentication and Firestore for pairing, WebRTC setup and encrypted text relay. You can run it on the Spark plan within its free quotas. No Cloud Functions deployment is required.

**What happens when a friend goes offline?** Your phone saves the message locally. If it already has the peer key, it can put encrypted text in the recipient’s Firestore inbox. Attachments wait for a WebRTC connection. The default build has no background push sender, so your friend may need to reopen Nisbat to receive messages.

**What do the ticks mean?** One tick means the message is waiting for delivery. Two black ticks mean your friend's app saved it. Two green ticks mean it appeared in their open, unlocked chat. Update both phones in place to use read receipts.

**Why is the dot red after delivery?** The dot turns green when your friend is viewing this conversation. It turns red when they leave or when their phone stops sending updates for ten seconds. They can receive messages while using another screen.

## Install on Android

1. Tap [Download APK](https://github.com/MANAN-1981/Nisbat/releases/latest/download/Nisbat.apk) on your phone. Open `Nisbat.apk` from **Downloads**.
2. If prompted, allow installation from the browser or file manager you used. Android 8 and newer call this **Install unknown apps**. On Android 7, look under **Settings → Security → Unknown sources**.
3. Tap **Install**, then **Open**. Turn off any temporary installation permission you enabled. Set a passcode and choose a display name of up to five characters, including at least one letter. Paired contacts can see this name.
4. Get both phones online. Show the contact QR in **Profile** on one phone and use the scanner in **Chats** on the other. One scan adds both contacts. Each invitation works once and expires after five minutes.

**Updating?** Install the latest APK over your existing production build to keep your chats. If you have a debug-signed build, transfer your history to another phone and verify it before uninstalling. Removing the app can erase your identity and messages.

**Upgrading from v2.0.0?** [Nisbat v2.0.1](https://github.com/MANAN-1981/Nisbat/releases/tag/v2.0.1) changes how phones pair. Update both phones and scan a fresh contact QR. Your previous local history stays on the phone, but a new peer ID can start a separate conversation. Pair again after switching phones or clearing app data. Clearing data also erases local chats.

## What you can use today

| Feature | Behavior |
| --- | --- |
| Pairing | A five-minute QR invitation grants access to a contact. The app uses device identities instead of phone-number accounts. |
| Messaging | A WebRTC data channel carries text and media. Firestore can relay encrypted text and acknowledgments. |
| Delivery | Local history, a persistent queue and per-peer receipts let interrupted sends resume or be retried. |
| Attachments | Media is encrypted locally and transferred in chunks. Both devices need a working data channel. |
| Privacy | Passcode and biometric app lock, encrypted history and local notifications. |
| Device migration | A separate one-time QR transfer moves identity keys, history and attachments across a local network. |

**Project status** · Android is the supported build target. The other Flutter platform folders are scaffolding. Running an independent installation requires your own Firebase project. This is a custom messaging protocol with [documented trust assumptions](SECURITY.md), and should not be treated as independently audited.

## Try the tests first

From a fresh checkout, run these commands with Flutter and Node.js installed. The example file is for tests only. Skip the copy if you already configured Firebase.

```sh
git clone https://github.com/MANAN-1981/Nisbat.git
cd Nisbat/nisbat
flutter pub get
test -f lib/firebase_options.dart || cp tool/firebase_options.dart.example lib/firebase_options.dart
flutter analyze --no-pub lib test
flutter test --no-pub
node --test rules-test/functions.test.js
```

On Windows the copy command is `Copy-Item tool/firebase_options.dart.example lib/firebase_options.dart`. For a runnable Android app, follow the [Firebase and Android setup](docs/setup.md). It covers the emulator, pairing two phones, signing your own APK and resolving common startup problems.

## How a message travels

```mermaid
flowchart LR
    A["Phone A · encrypted history"] --> Q["Local send queue"]
    Q -->|Channel open| W["WebRTC data channel"]
    W -->|Text or media| B["Phone B · encrypted history"]
    Q -->|Channel unavailable| F["Firestore inbox"]
    F -->|Encrypted text| B
    B -->|Delivery receipt| A
```

The diagram follows message delivery. Firebase also authenticates peers and coordinates WebRTC signaling. See the [connection and queue walkthrough](docs/architecture.md) for the distinction between a direct channel, a TURN relay and a Firestore inbox.

## Technology stack

| Layer | Implementation |
| --- | --- |
| App | Flutter, Dart, Material, Provider and dynamic color |
| Connections | flutter_webrtc, ICE, STUN and optional TURN |
| Backend | Anonymous Firebase Authentication and Cloud Firestore |
| Peer IDs and payloads | SHA-256 of the anonymous UID, X25519 key agreement, HKDF-SHA256 and AES-256-GCM |
| Local storage | Hive, flutter_secure_storage and encrypted attachment files |
| Device features | QR generation and scanning, local_auth, file_picker, video_player and local notifications |
| Verification | Flutter tests, Node’s test runner, the Firestore emulator and Android SDK signing tools |

## Find the code

| Start here | Purpose |
| --- | --- |
| [App entry point](nisbat/lib/main.dart) · [Screens](nisbat/lib/features) | Startup, lock, pairing, contacts, chat and settings |
| [Peer session](nisbat/lib/services/peer_session.dart) · [Pairing](nisbat/lib/features/pairing/screens) | Anonymous sign-in, single-use invitations and contact grants |
| [P2P service](nisbat/lib/services/p2p_service.dart) · [Signaling](nisbat/lib/services/signaling_service.dart) | Connection lifecycle, keys, data channels and relay |
| [Queue](nisbat/lib/services/message_queue_manager.dart) · [Storage](nisbat/lib/data/local) | Retries, receipt reconciliation and encrypted files |
| [Firestore rules](nisbat/firestore.rules) · [Rules tests](nisbat/rules-test) | Authorization policy and local checks |
| [Flutter tests](nisbat/test) · [Release guide](MOBILE_RELEASE_GUIDE.md) | Regression tests and Android packaging |

## Participate

Read [Contributing](CONTRIBUTING.md) for the development workflow and [Security](SECURITY.md) for private reporting. Use [issues](https://github.com/MANAN-1981/Nisbat/issues) for reproducible non-sensitive bugs and feature proposals.

Nisbat source code is available under the [MIT License](LICENSE). Dependencies remain subject to their respective licenses.
