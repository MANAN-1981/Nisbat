# Security policy

## Report privately

Use [Report a vulnerability](https://github.com/MANAN-1981/Nisbat/security/advisories/new). Include the version or commit, Android version, expected behavior, observed impact and the smallest reproduction using synthetic accounts and messages. Keep sensitive information out of public issues, screenshots and logs.

Never send keystores, signing passwords, recovery files, access tokens, pairing or migration QR codes, private messages or real device databases. Use systems you control and do not test against other people's accounts or deployed services.

## Scope and maintenance

Security fixes target the current `main` branch. There is no separate long-term support branch or guaranteed response time. The first public snapshot is Android 2.0.0 build 2. Tests cover selected controls and failure paths. They do not certify a deployment or constitute an independent cryptographic audit.

## Trust boundaries

| Boundary | Protection and limits |
| --- | --- |
| Devices | Local keys rely on the OS secure storage implementation. An unlocked or compromised device can expose plaintext. A temporary plaintext media file can exist during playback. |
| Contacts | Pair in person and check who is displaying the QR. A migration code includes transfer secret material and can move identity keys. Never share it as a contact invitation. |
| Peer encryption | X25519 key agreement and HKDF-SHA256 derive keys for AES-GCM. The app depends on the integrity of peer key distribution and endpoint storage. It does not implement the Signal Double Ratchet or promise forward secrecy or post-compromise recovery. |
| Firebase | The backend authenticates identities, coordinates WebRTC and can retain encrypted text. Peer IDs, timing, signaling metadata, grants, delivery records and device tokens are sensitive. A data-only wakeup still carries routing metadata. Admin SDK access must be constrained independently of client rules. |
| Network | WebRTC peers can learn network addressing information. STUN and optional TURN providers can observe connection metadata. A TURN server and a Firestore inbox have different roles. |
| Distribution | Verify the signing certificate against a trusted independent record. Never reuse a debug key for production. Forks should use their own package ID and signing key. |

## Before deployment

Run the [local checks](docs/setup.md), review [access and storage](nisbat/DATABASE.md), and validate the actual deployed rules, runtime permissions, invitation expiry, revocation and notification payloads in staging. Use the [release guide](MOBILE_RELEASE_GUIDE.md) for the public certificate fingerprint. Keep independent backups of signing material outside the source tree.
