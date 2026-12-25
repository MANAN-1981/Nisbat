# Nisbat storage and upgrade guide

This guide describes the Flutter app, the local encrypted database schema **2**, and the accompanying Firestore policy. The local schema and the phone-transfer format have separate version numbers.

## Storage on a phone

Each device profile uses its own Hive directory. The active profile and key material are kept in platform secure storage. The default profile uses the documents directory. The recovery archive uses the same encryption key as the rest of the profile and cannot replace a lost key.

| Encrypted Hive box | Key | Stored value |
|---|---|---|
| `contacts` | Trimmed, lowercase peer ID | Peer ID, case-sensitive public key, nickname and last-seen time |
| `local_nicknames` | Normalized peer ID | Device-local display name |
| `messages` | Outgoing ID, or an incoming key derived from sender and wire ID | Original ID, peer, direction, type, text or attachment path, message timestamp, status and sequence |
| `outbound_queue` | Outgoing message or receipt ID | Retry and routing metadata. History supplies text and the current media path. Read batches hold only a list of incoming IDs |
| `message_acks` | Outgoing ID and normalized peer, with a bounded fallback for long keys | Sender, recipient, send time, delivery time, state and optional failure reason |
| `inbound_dedup` | Same incoming key as history | Local arrival clock for sorting and unread state. Old unscoped timestamps age out |
| `chat_reads` | Normalized peer ID | Last local arrival marked read, used for legacy unread counts. New incoming rows track `received` and `read` individually |
| `app_meta` | Metadata name | String values including `schema_version` and the last seen release |
| `legacy_recovery` | Independent integer archive ID | Original box, original key and original value preserved during migration |

The wire ID stays unchanged. Incoming keys are `in:` followed by the SHA-256 hex digest of a JSON array containing the normalized peer ID and original message ID. The same ID can be received from two different peers and can also match a locally generated outgoing ID without replacing another row.

Images and videos are authenticated encrypted files. Message history references their local paths. The application decrypts images in memory and creates a temporary cache file for video playback. The viewer cleans up on close and failure, and startup clears abandoned playback files. Files selected by users outside app storage remain under their control.

## Delivery and restart

1. Persist an outgoing text or encrypted attachment reference in history, then create its receipt and queue metadata. The app does not put a second copy of the message body or file path in new queue entries.
2. On startup, reconcile queue rows and history. Recover a usable older queue-only row into history. Preserve ambiguous or unreadable records in encrypted recovery. Never take the payload from a different peer's history.
3. A completed receipt or delivered row wins over an outstanding retry. Repair pending sends without replaying old sent history that has no evidence of an incomplete delivery. Keep exhausted retries available for manual retry. Restore per-peer outbound sequence counters from history.
4. For incoming messages, use the saved history entry to identify duplicates. The local arrival time drives unread counts independently of a delayed sender clock. Original message times stay available for display.
5. For a valid acknowledgment, persist the receipt and delivery status before removing the queue entry. The new read state uses Hive enum value 4. Older values keep their original numbers. A read confirmation implies delivery and survives duplicate or out-of-order acknowledgments. Completed receipts can be pruned after seven days if the queue entry is gone. The message keeps its final state.
6. Pending read batches survive restart in the same encrypted queue. They use a fresh UUID and reference up to 64 incoming messages from one peer. Recovery checks those references and never inserts a receipt into chat history. The queue distinguishes an unconfirmed direct send (`sent`) from a committed inbox write (`relayed`).

Hive writes across multiple boxes are separate operations. Restart reconciliation handles interruptions at those boundaries. It does not restore previously deleted data.

## Firestore

For contact pairing v2, the app and rules compute each peer ID as the lowercase hex SHA-256 digest of the anonymous Firebase UID encoded as UTF-8. These routes are independent of the local Hive schema version. The default Spark configuration uses the following paths.

| Document path | Purpose and access |
|---|---|
| `v2_access/{owner}/contacts/{reader}` | Contact access grant. One scan creates grants in both directions |
| `v2_access/{owner}/invites/current` | UUID v4 code and server creation timestamp. Valid for five minutes. Refresh replaces it and successful redemption deletes it |
| `v2_active_chat_presence/{owner}` | Shared public session key and timestamps for authorized contacts. No current conversation ID |
| `v2_active_chat_presence/{owner}/viewing/{viewer}` | A timestamp readable only by the named, authorized contact. Foreground chats refresh every four seconds. The client expires the signal after ten seconds |
| `v2_signaling_rooms/{room}` and its `candidates` subcollection | Offer, answer, connection state and ICE records for the two participants |
| `v2_relay_messages/{recipient}/inbox/msg_{sender}_{id}` | Encrypted text or read batch with sender, envelope ID, sequence and send time |
| `v2_relay_messages/{recipient}/inbox/ack_{sender}_{id}` | Acknowledgment bound to the original envelope. Here the sender is the peer acknowledging delivery |

Both transports use the existing encrypted text envelope. A read batch has sequence zero and an authenticated payload beginning with byte `0xff` followed by a UTF-8 JSON list of message IDs. Ordinary UTF-8 text cannot begin with that byte. Receipt IDs are matched to outgoing history for the authenticated peer. A delivery acknowledgment for a read batch clears just that queue entry. Update both phones in place. Older clients cannot decode read batches.

The `v2_` collections isolate anonymous routes from earlier grants, inboxes and presence records. Changing rules leaves historical cloud records in place. The default build has no automatic push sender. Optional push code uses `device_tokens/{owner}` and `fcm_wakeup_queue/{event}` for registration and routing metadata.

## Upgrades and operational checks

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
./rules-test/run.ps1 -EmulatorJar ../.dist/firestore-1.20.2.jar
```

The Firestore suite uses a loopback demo project with synthetic claims. The Flutter suite uses temporary profiles, mock secure storage and a loopback phone transfer. Production deployment and two-device behavior require separate verification.
