# Optional and legacy Firebase functions

For the default Spark setup, follow [Android and Firebase setup](../../docs/setup.md#connect-your-own-backend). Deploy only anonymous authentication and Firestore rules. Leave the functions in this directory undeployed. QR pairing, signaling and encrypted text relay work without a function endpoint.

## Services

- `peerLogin` is the legacy custom-token endpoint. The current app uses anonymous Firebase Authentication. The [current policy](../firestore.rules) requires an anonymous provider and derives the peer ID from its UID.
- `wakeup` is the optional HTTPS sender. The app authenticates with its anonymous Firebase ID token. It registers its own FCM token on launch once per UTC day or when the token changes. For an offline text or attachment it posts just the recipient peer ID and message ID. The function derives the sender from the verified token and checks the recipient's live Firestore contact grant. It sends no message body, names or media.

## Daily limit

- Push-enabled builds use one **server-side allowance of 50 notifications per recipient per UTC day** across all senders, direct messages and push. The server uses the anonymous peer ID and its own clock. Each reservation and the destination token are committed together in Realtime Database. Updating the token preserves the count.
- An offline sender supplies `recipientPeerId` and `messageId`. The function checks the contact grant, reserves a slot and calls FCM once. The sender receives the same empty success response for capped, duplicate, missing or unauthorized destinations. There is no sender-side counter. Sign-in failures cannot consume another user's allowance.
- A phone receiving a message directly supplies `senderPeerId` and `messageId`. It can only claim a slot for itself. A successful claim returns the server date in `X-Nisbat-Alert-Day`. It sends no FCM message. A push already has a reservation. Local markers prevent two displays when the paths race. A failed or denied claim silences only the alert.
- The server keeps the current and previous UTC days of hashed message IDs so a push followed by delivery across midnight uses one slot. The next day's first successful claim rolls the list forward automatically. Data-only pushes expire after five minutes or at midnight, whichever comes first. An uncertain FCM failure retains its reservation. Actual delivery can be lower than 50. The Firebase SDK may retry a network request.
- Default Spark builds use local alerts only. They check the Firebase sign-in token's issue date, refreshing it when the phone's date differs. They retain local slots across midnight and reject a backwards reset. This fallback is device-local and cannot survive erasure of app data. Chat delivery, read receipts, history and attachments are independent of both modes.

## Capacity and cost

1,000 recipients × 50 notifications × 30 days gives **1,500,000 possible reservations**. A 31-day month allows 1,550,000. Each wakeup or direct claim uses one invocation. In a race both requests may reach the function, but only one wins. Registrations, suppressed requests and other functions also count toward usage. A per-recipient cap cannot impose a monthly billing cutoff.

[Firebase requires Blaze to deploy functions](https://firebase.google.com/docs/functions/get-started). [Pricing](https://firebase.google.com/pricing) includes 2 million invocations per month with separate compute, networking, build, storage and database allowances. A zero bill is not guaranteed. The function scales down to zero with a maximum of five instances. Monitor actual execution duration and [Realtime Database download traffic including overhead](https://firebase.google.com/docs/database/usage/billing).

The sender uses no Firestore queue writes or deletes. Direct claims, missing tokens, known duplicates and full recipients skip the grant lookup. At 50,000 eligible offline wakeups a day, authorization alone can consume all [50,000 no-cost Firestore reads](https://firebase.google.com/docs/firestore/pricing). Pairing, presence and message relay have their own usage. Keep push off if billing is unacceptable.

## Enable on a dedicated staging project

1. Complete [Android and Firebase setup](../../docs/setup.md#connect-your-own-backend). Use an approved Blaze project with spending alerts. Create its default Realtime Database in locked mode **before deploying** so Firebase supplies its URL to the Admin SDK. Configure FCM for Android. The runtime identity needs access to read Firestore contact grants, use the private database and send FCM messages.
2. Merge the `database` entry from [firebase.example.json](../firebase.example.json) into the local Firebase configuration. [database.rules.json](../database.rules.json) denies **all** client access. If the database is shared, preserve the other paths and ensure no parent rule grants access to `wakeup`. Check the target project carefully.
3. From `nisbat`, run the local checks below first. Deploy only the rules and the new function to the configured staging project.

```powershell
firebase deploy --only "firestore:rules,database,functions:wakeup" --project $project
flutter build apk --debug --no-pub --dart-define=ENABLE_PUSH_WAKEUPS=true --target-platform 'android-arm,android-arm64'
```

4. Confirm the function is reachable at `https://us-central1-<project-id>.cloudfunctions.net/wakeup`. Use the push-enabled build on both phones. The signed Android build script also accepts `-EnablePushWakeups`. Default builds remain compatible with Spark. The updated Firestore rules disable new writes to the old queue. Drain old events and retire any previously deployed `sendWakeupPush` before testing the cap. Legacy push builds need updating. Existing chat data stays in place.
5. Run the [two-phone check](../../docs/setup.md#two-phone-check). With the receiver outside the chat, test offline wakeups, direct delivery, reconnects and a restart. Verify message 51 still arrives silently, a different recipient still gets an alert, and alerts resume after midnight UTC. Also test token rotation, denied notification permission and revoking a contact.

## Local checks

From the Flutter project directory use Node 22 for the functions and Java 21 for the Firestore emulator. Switch to Node 24.12 or newer for the rules test dependencies. The PowerShell harness starts the emulator on a loopback port with a demo project and stops it on completion.

```powershell
npm --prefix functions ci --ignore-scripts --no-audit
node --test rules-test/functions.test.js
./rules-test/run-database.ps1 -EmulatorJar ../.dist/database-4.11.2.jar
# Switch to Node 24.12+ for the emulator test client.
npm --prefix rules-test ci --ignore-scripts --no-audit
./rules-test/run.ps1 -EmulatorJar ../.dist/firestore-1.20.2.jar
firebase emulators:exec --only "auth,firestore,database" --project demo-nisbat "node --test rules-test/wakeup.integration.js"
flutter test --no-pub --dart-define=ENABLE_PUSH_WAKEUPS=true
```

The JAR paths are local to the review workstation. [CI](../../.github/workflows/checks.yml) identifies both pinned downloads. The database harness verifies its JAR checksum and runs multiple Admin SDK clients against a loopback database. The tests mock FCM and never send real alerts.

To repeat the full 30-day simulation, set `$env:NISBAT_FULL_MONTH = '1'` before running `node --test rules-test/functions.test.js`. The default runs one day. The extended test submits 51 requests per recipient each day from four senders and expects 1,500,000 accepted alerts plus 30,000 suppressed requests. It checks the counting logic without measuring cloud throughput or cost.

For an upgrade, run the [two-phone check](../../docs/setup.md#two-phone-check). Updating the app or rules leaves any existing deployed functions and legacy records in place. Review their access and retention separately.
