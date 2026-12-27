# Nisbat storage and upgrade guide

This guide describes the Flutter app, the local encrypted database schema **2**, and the accompanying Firestore policy. The local schema and the phone-transfer format have separate version numbers.

## Storage on a phone

Each device profile uses its own Hive directory. The active profile and key material are kept in platform secure storage. The default profile uses the documents directory. The recovery archive uses the same encryption key as the rest of the profile and cannot replace a lost key.

| Encrypted Hive box | Key | Stored value |
|---|---|---|
| `contacts` | Trimmed, lowercase peer ID | Peer ID, case-sensitive public key, legacy nickname, last-seen time and optional cached display name |
| `local_nicknames` | Normalized peer ID | Private nickname that overrides a contact’s display name on this device |
| `messages` | Outgoing ID, or an incoming key derived from sender and wire ID | Original ID, peer, direction, type, text or attachment path, message timestamp, status, sequence and optional local arrival time in field 8 |
| `outbound_queue` | Outgoing message or receipt ID | Retry and routing metadata. History supplies text and the current media path. Read batches hold only a list of incoming IDs |
| `message_acks` | Outgoing ID and normalized peer, with a bounded fallback for long keys | Sender, recipient, send time, delivery time, state and optional failure reason |
| `inbound_dedup` | Same incoming key as history | Compatibility mirror of the arrival clock for older builds. Field 8 takes precedence. Old unscoped timestamps age out |
| `chat_reads` | Normalized peer ID | Last local arrival marked read, used for legacy unread counts. New incoming rows track `received` and `read` individually |
| `app_meta` | Metadata name | Schema, display name, last seen release, normalization and legacy media flags, and `removed:<peer>` set to `pending` or `revoked` |
| `legacy_recovery` | Independent integer archive ID | Original box, original key and original value preserved during migration |

The wire ID stays unchanged. Incoming keys are `in:` followed by the SHA-256 hex digest of a JSON array containing the normalized peer ID and original message ID. The same ID can be received from two different peers and can also match a locally generated outgoing ID without replacing another row.

Images and videos are authenticated encrypted files. Message history references their local paths. The application decrypts images in memory and creates a temporary cache file for video playback. The viewer cleans up on close and failure, and startup clears abandoned playback files. Files selected by users outside app storage remain under their control.

### Removal and profile changes

Removing a contact retains history, read state, private nickname and queued sends. A durable marker pauses that peer before local removal. Sign-in retries unfinished grant deletions. A new QR pairing can resume work for the same peer ID. Re-pairing a different route never moves old history or sends by name.

Each new import uses a separate named Firebase app tied to the staged profile. Existing installs and pre-update imports keep their current routes. Imported work waits for confirmed grants in the new namespace. No anonymous login credentials move between phones. Existing users of optional push should update the sender function to include the recipient ID. Scoped profiles ignore unaddressed wakeups.

## Delivery and restart

1. Persist an outgoing text or encrypted attachment reference in history, then create its receipt and queue metadata. The app does not put a second copy of the message body or file path in new queue entries.
2. On startup, reconcile queue rows and history. Recover a usable older queue-only row into history. Preserve ambiguous or unreadable records in encrypted recovery. Never take the payload from a different peer's history.
3. A completed receipt or delivered row wins over an outstanding retry. Repair pending sends without replaying old sent history that has no evidence of an incomplete delivery. Keep exhausted retries available for manual retry. Restore per-peer outbound sequence counters from history.
4. For incoming messages, use the saved history entry to identify duplicates. The local arrival time drives unread counts independently of a delayed sender clock. Original message times stay available for display.
5. For a valid acknowledgment, persist the receipt and delivery status before removing the queue entry. The new read state uses Hive enum value 4. Older values keep their original numbers. A read confirmation implies delivery and survives duplicate or out-of-order acknowledgments. Completed receipts can be pruned after seven days if the queue entry is gone. The message keeps its final state.
6. Pending read batches survive restart in the same encrypted queue. They use a fresh UUID and reference up to 64 incoming messages from one peer. Recovery checks those references and never inserts a receipt into chat history. The queue distinguishes an unconfirmed direct send (`sent`) from a committed inbox write (`relayed`).

Hive writes across multiple boxes are separate operations. Saving history accepts a send. Later metadata failures retry under that same ID. Startup reconciles interrupted writes. Ciphertext-only legacy data is archived without converting it into outgoing plaintext. Chat pages, summaries and unread counts come from a rebuildable per-peer index. Each queue poll groups due work in one pass.

An overdue media acknowledgment consumes the retry budget. Exhausted read batches get one more attempt on a successful reconnection. The receiver stages encrypted wire frames on disk, then authenticates and writes them in order. Allow space for both the staging file and the final encrypted attachment. Startup cleanup targets only unreferenced generated files under the active profile’s `managed_media` directory.

## Firestore

For contact pairing v2, the app and rules compute each peer ID as the lowercase hex SHA-256 digest of the anonymous Firebase UID encoded as UTF-8. These routes are independent of the local Hive schema version. The default Spark configuration uses the following paths.

| Document path | Purpose and access |
|---|---|
| `v2_access/{owner}/contacts/{reader}` | Contact access grant. One scan creates grants in both directions |
| `v2_access/{owner}/invites/current` | UUID v4 code and server creation timestamp. Valid for five minutes. Refresh replaces it and successful redemption deletes it |
| `v2_active_chat_presence/{owner}` | Public session key, optional `displayName` and timestamps. Only the owner can write. The owner and authorized contacts can read. No current conversation ID |
| `v2_active_chat_presence/{owner}/viewing/{viewer}` | Private fallback when direct viewing heartbeats are unavailable. The foreground chat checks every four seconds. The signal expires after ten seconds |
| `v2_signaling_rooms/{room}` and its `candidates` subcollection | Offer, answer, connection state and ICE records for the two participants |
| `v2_relay_messages/{recipient}/inbox/msg_{sender}_{id}` | Encrypted text or read batch with sender, envelope ID, sequence and send time |
| `v2_relay_messages/{recipient}/inbox/ack_{sender}_{id}` | Acknowledgment bound to the original envelope. Here the sender is the peer acknowledging delivery |

Both transports use the existing encrypted text envelope. A read batch has sequence zero and an authenticated payload beginning with byte `0xff` followed by a UTF-8 JSON list of message IDs. Ordinary UTF-8 text cannot begin with that byte. Receipt IDs are matched to outgoing history for the authenticated peer. A delivery acknowledgment for a read batch clears just that queue entry. Update both phones in place. Older clients cannot decode read batches.

The `v2_` collections isolate anonymous routes from earlier grants, inboxes and presence records. Changing rules leaves historical cloud records in place. The default build has no automatic push sender. Legacy Firestore `device_tokens` records remain private. New writes to `fcm_wakeup_queue` are disabled.

[Optional wakeups](functions/README.md) store the FCM token at `wakeup/{recipient}/token`. The sibling `quota` holds a UTC date and at most 50 hashed sender/message pairs per day for today and yesterday. Only the server can access these records. The same transaction reserves a push or direct alert against today's allowance and selects the current registration for a push. Token rotation preserves the quota. Phones retain private display markers across midnight. Only builds without the function use local slot files. No notification record contains message content.

## Upgrades and operational checks

- Schema 2 retains existing Hive type IDs and field numbers. The optional arrival field falls back to the prior clock. The `normalized_v2` marker avoids repeated conversion and is cleared on import. The legacy contact nickname field stays reserved. User overrides remain in `local_nicknames`.
- Export stages encrypted box files on disk and retries when a write overlaps capture. Busy exports can stop and ask for a retry. Unlisted attachment paths prevent activation. A listed file already missing from the source still appears in the missing-file count.
- Deploy the updated rules for room closure before relying on late ICE rejection. Inbox catch-up uses 16-document windows ordered by server creation time and document ID, processing up to four callbacks per batch. Undelivered messages stay in Firestore. No automatic expiry deletes chat content.

- Deploy the updated Firestore rules before installing the display-name build. Older rules reject presence writes containing `displayName`. The name is readable profile metadata in Firestore. It is separate from encrypted message bodies.
- A missing or invalid local name triggers setup after passcode creation or the next unlock. Saving writes to the active encrypted profile, which also travels with a phone transfer. The app publishes the name immediately when signed in and again on sign-in, including after offline setup. Older Hive contacts read field 4 as null. Contacts without a name appear as `Unknown contact` unless given a local nickname. Peer IDs still route every conversation.
- Profiles without a schema marker and schema 1 are accepted. Schema 2 startup also checks legacy rows left by an interrupted import. Unknown versions stop before history conversion. Missing keys and failed integrity checks stop startup instead of silently recreating or truncating history.
- Legacy message direction, sequence and recognized delivery state are retained. Unsupported rows remain in encrypted recovery for future repair. The profile screen shows the archived count.
- New phone transfers emit format 4. The new importer also recognizes format 3. Update both devices for the new export. An import uses a staging directory, authenticates attachments, remaps paths and checks the schema before activating the new profile on restart. Keep the old phone until the restored history and media have been checked.
- Follow the [Firebase setup](../docs/setup.md#connect-your-own-backend) and coordinate the policy change with an update on both phones. Scan a new `NISBAT:2` invitation. An in-place update keeps local records under their old peer IDs. Re-pairing does not redirect those records or pending sends to a different ID. Repeat pairing after a transfer or app data reset.
- If the database cannot open, do not clear app storage or uninstall. Check device unlock, free space, app version and availability of the original profile key. Production data is never required for the regression tests.

## Verification

From the Flutter directory, with restored dependencies and a local Firebase emulator JAR, run these checks.

```powershell
flutter test --no-pub --reporter expanded
flutter analyze --no-pub lib test
node --test rules-test/functions.test.js
./rules-test/run-database.ps1 -EmulatorJar ../.dist/database-4.11.2.jar
./rules-test/run.ps1 -EmulatorJar ../.dist/firestore-1.20.2.jar
```

The Firestore suite uses a loopback demo project with synthetic claims. The Flutter suite uses temporary profiles, mock secure storage and a loopback phone transfer. Production deployment and two-device behavior require separate verification.
