# Firebase services for Nisbat

The mobile app needs both functions and the Firestore policy in the parent directory. Existing clients lack Firebase peer authentication and will lose Firestore access when the policy is enforced. Coordinate the rollout with an app update.

## Services

- `peerLogin` accepts an HTTPS POST in `us-central1`. It verifies a signed, project-specific timestamp, records the last accepted timestamp in the server-only `login_clock` collection, and issues a [Firebase custom token](https://firebase.google.com/docs/auth/admin/create-custom-tokens). The UID is the SHA-256 hex digest of the device's public identity key. The client clock must be within 90 seconds of server time.
- `sendWakeupPush` processes `fcm_wakeup_queue`, reads a server-only device token and sends a data-only alert with type, sender ID and message ID. Message text and display names are excluded even for existing events.
- `firestore.rules` checks the signed-in UID and the Nisbat claim. Existing saved contacts receive access on startup. New pairing invitations expire in five minutes. Removing a contact requests revocation of that contact's access.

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

## Rollout

1. Start with a staging project. Configure Firebase Authentication and the Firestore database. Grant the runtime service identity the minimum required access to sign custom tokens, maintain login timestamps, read device tokens, send FCM and clean up events. Keep service-account credentials off the client.
2. Compare and preserve the existing project rules. The included policy denies access outside Nisbat's declared collections. Merge any unrelated application rules before deploying to a shared project.
3. Install the functions from the lockfile. Deploy the notification function and login endpoint, then the rules in a coordinated client rollout. Verify the [runtime settings](https://firebase.google.com/docs/functions/manage-functions) and the deployed URL against the client's project and region.
4. On two updated phones check sign-in, QR pairing, delivery and receipts, notification taps, revocation and encrypted migration. Confirm with an unrelated test account that presence and mailbox access are denied. Verify the deployed rules match the tested policy before release.
5. Review retention for expired invitations and legacy notification records. An app update cannot recall payloads that were already sent.
