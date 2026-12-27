# How Nisbat works

[Overview](../README.md) · [Setup](setup.md) · [Storage schema](../nisbat/DATABASE.md) · [Trust boundaries](../SECURITY.md)

## From launch to an authenticated phone

[main.dart](../nisbat/lib/main.dart) initializes the app lock, clears temporary playback files and initializes Firebase. It starts notifications and then opens encrypted Hive storage. A storage failure displays a recovery warning. Preserve the app’s data if you see that warning.

[PeerSession](../nisbat/lib/services/peer_session.dart) reuses a Firebase anonymous session or signs in anonymously. Both the app and [rules](../nisbat/firestore.rules) derive the routing ID as the lowercase hexadecimal SHA-256 digest of the UTF-8 bytes of the Firebase UID. The ID addresses this installation. It is separate from the locally stored keys.

```mermaid
sequenceDiagram
    participant A as Phone A
    participant F as Firebase
    participant B as Phone B
    A->>F: Sign in anonymously and create invitation
    B->>F: Sign in anonymously
    A-->>B: Show pairing QR in person
    B->>F: Consume invitation and write both contact grants
    F-->>A: Contact added
    A->>F: Publish offer and ICE candidates
    B->>F: Answer and publish ICE candidates
    A->>B: Open WebRTC data channel
    B-->>A: Channel ready
```

## Pairing and establishing a connection

The [pairing screen](../nisbat/lib/features/pairing/screens/qr_display_screen.dart) shows `NISBAT:2|<owner peer ID>|<UUID v4>`. Refreshing replaces the previous invitation. The scanner submits a Firestore batch that consumes the invitation and creates contact grants in both directions. The rules check the code and enforce a five-minute lifetime using server time. Contact grants control access to presence, signaling and encrypted text delivery.

Both phones must update and pair again when upgrading from the original QR format. An in-place update preserves local records. Earlier conversations remain associated with their old peer IDs. Moving to another phone or resetting app data can change the anonymous UID, so contacts need a fresh scan. Clearing app data also removes local history.

[SignalingService](../nisbat/lib/services/signaling_service.dart) carries session descriptions and ICE candidates in Firestore. [P2PService](../nisbat/lib/services/p2p_service.dart) owns the active connection and channel. STUN helps discover reachable addresses. An optional TURN server can forward WebRTC traffic when direct traversal fails. A TURN connection still carries a live data channel. A Firestore inbox can hold text while a device is disconnected.

The client uses a persisted X25519 key pair for shared-secret derivation. HKDF-SHA256 produces a 32-byte key for AES-GCM payload encryption. The QR carries a routing ID and invitation code. Peer encryption keys arrive through Firebase, so their distribution is a [trust boundary](../SECURITY.md).

## The send and receive loop

1. **Save locally.** The client allocates a message ID and sequence number. Outgoing history holds content or the local media reference. The [queue](../nisbat/lib/services/message_queue_manager.dart) stores retry metadata.
2. **Wait for the peer key.** Work remains queued until key material is available. A relay record that arrives before its key can be processed later.
3. **Choose the path.** Text goes directly when the channel is connected. If the send fails, the app uses the encrypted Firestore inbox. If the channel accepts the message but no receipt arrives within two seconds, the next queue pass sends the same ID through the inbox, even if the channel still reports open. The queue runs every three seconds. A confirmed inbox write waits for the recipient's acknowledgment. Media waits for a live channel.
4. **Receive and acknowledge.** The receiver processes a sender's incoming text in order, checks for duplicates, decrypts, saves locally, then acknowledges. The sender shows one tick while waiting and two black ticks on delivery. A Firestore write alone leaves one tick.
5. **Confirm visibility.** The unlocked foreground chat checks visible incoming bubbles after layout and scrolling. A read receipt names only those IDs. It travels through the same encrypted queue and can arrive before a delivery acknowledgment. Two green ticks mean seen. Both phones need the update to exchange read receipts.
6. **Reconcile.** A committed receipt takes priority over retry metadata. The sender checks the peer and message ID before clearing the pending entry. On restart the app reconciles history, receipts and pending rows. Network outages leave work queued. Other send failures use increasing delays up to 60 seconds with a default budget of 12 attempts and manual retry for failed messages.

The chat header dot describes **this conversation**. An open, unlocked chat sends a viewing heartbeat every four seconds. Acknowledged direct heartbeats suppress periodic cloud writes. Older peers and disconnected channels use the private Firestore viewing document about every eight seconds. Exiting clears presence. Without further updates the signal expires after ten seconds. Cached snapshots cannot turn the dot green.

[Delivery tests](../nisbat/test/delivery_test.dart) cover late keys, delayed messages, overlapping sends and incomplete frames. [Database tests](../nisbat/test/database_test.dart) cover restart recovery and peer isolation. The [database guide](../nisbat/DATABASE.md) gives collection names, schema changes and upgrade behavior.

## Media, notifications and migration

**Media.** The sender checks a nonzero size up to 768 MiB. [AttachmentStore](../nisbat/lib/data/local/attachment_store.dart) works in 48 KiB chunks. This is a code limit, not a throughput guarantee. Transfer depends on network conditions, available space and the lifetime of the peer connection. A playable decrypted copy may temporarily exist on the receiving device.

**Notifications.** In [push-enabled builds](../nisbat/functions/README.md), one authenticated HTTPS function limits each recipient to 50 alert reservations per UTC day across direct messages and push. [NotificationService](../nisbat/lib/services/notification_service.dart) deduplicates displays across foreground and background delivery. The default Spark build uses local slots and a Firebase-issued date. If Android stops Nisbat, reopen it online to collect encrypted text and resume transfers. Message delivery remains independent of alerts.

**Migration.** [MigrationService](../nisbat/lib/services/migration_service.dart) starts a temporary local IPv4 server. The QR offer contains a local endpoint and secret token with a default five-minute lifetime. The new phone uses that token for an encrypted transfer of identity keys, database key, records and media. The importer stages data before replacing active state. Treat the migration QR as a secret. Verify history and media on the receiving device before retiring the original phone.
