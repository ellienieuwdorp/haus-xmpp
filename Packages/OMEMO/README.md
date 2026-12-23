# OMEMO

Encrypted messaging policy: device discovery, fingerprint trust, profile selection, sealing the outbox, authenticating incoming ciphertext, replay suppression and recovery. It has no UI, Keychain, socket or hosted-service code. It builds on `OMEMOCrypto` (vetted cryptography), `XMPPProtocol` (typed wire values and the transport) and `MessageStore` (atomic persistence). Private groups are described in [GROUPS.md](GROUPS.md), reactions in [REACTIONS.md](REACTIONS.md).

## Public surface

- `OMEMOService`: the actor every operation goes through. Direct chats: `initialize`, `refreshDevices`, `overview`, `setTrust`, `prepareAvailableMessages`, `outgoingEnvelope`, `receive`, `retryPendingIncoming`, `hasDurableIncomingDisposition`, `canReplay`, `reconcileArchivedOutgoing`. Updates: `queueReactions`, `queueRetraction`, `queueCorrection`, `queueReceipt`, `prepareAvailableUpdates`, `flushUpdates`, and the `receivePlaintext…` entry points for legacy peers. Own devices: `ownDevices`, `refreshOwnDevices`, `retireOwnDevice`, `maintainLocalAdvertisement`, `repairSession`. Key loss: `unreadableStates`, `startOver`.
- `OMEMOTransport` and `OMEMOGroupTransport`: the network the service needs; `XMPPClient` conforms, tests use an in-memory server.
- `StateProtection`: AES-GCM over the state blob with the account as associated data, keyed by a device-local key the app supplies.
- `EncryptionDevice`, `DeviceTrust`, `EncryptionOverview`, `OMEMOError` (user-facing descriptions included), `AttachmentTransfer`.

## Guarantees

1. A message is saved as a queued intention before encryption; it is not sent yet.
2. Each operation loads an ephemeral engine from the account-bound state snapshot and commits the advanced ratchets, the exact envelope, the recipient fingerprint set and the message state in one SQLite transaction with a revision check. A failed operation discards the engine; it never advances durable ratchets. No network call runs inside a transaction.
3. The sender may claim only the returned set of prepared IDs; messages queued meanwhile wait for the next pass. Trust is revalidated before ciphertext is handed out. A retry reuses the saved envelope and stanza ID; ciphertext that was never written is sealed again when the recipients changed, and ciphertext that may have been written keeps its recipients: a device trusted since misses that message, and one no longer trusted or listed fails it with `recipientSetChanged`.
4. Incoming ciphertext from an unknown or undecided device is retained before any key fetch or trust wait. A message request's stays sealed and unanswered until the user takes part in the chat. Replay identity is the ciphertext addressed to this device plus profile, sender device, IV and payload, scoped by account and sender; outer IDs never change it. Authentication, ratchet advancement, the stored message, the replay outcome and any key-exchange answer commit together. One bad pending message never blocks the others.
5. A stream or archive acknowledgement is safe only when `hasDurableIncomingDisposition` (or `hasDurableGroupDisposition`) is true. A storage failure leaves nothing durable, so the caller must not acknowledge.
6. Retained ciphertext is not authenticated content: `pendingConversations` exposes only addresses and counts. A `sentAt` passed to `receive` must come from a validated archive or delivery context; it can correct a retained arrival time, and only for the exact same envelope and conversation.
7. Swift actors serialize in-process work. Revision checks reject stale commits from another process sharing the database (the notification extension); transport ownership is the `MessageStore` lease.

## Profiles and trust

- Legacy OMEMO (`eu.siacs.conversations.axolotl`) encrypts the body only. OMEMO 2 (`urn:xmpp:omemo:2`) encrypts a bounded XEP-0420 SCE envelope and checks the sender and recipient affixes it carries.
- Both profiles share one identity pair per device ID, with separate prekeys and sessions. State whose profiles disagree on the identity fails closed and is never repaired by replacing an identity.
- `EncryptionVersionPolicy` chooses a direct chat's profile: OMEMO 2 when every trusted device in it, own ones included, is known to read it, and legacy otherwise. Only a refresh that read both profiles' lists decides; a failed or missing answer changes nothing, and holds sends if the legacy list may name a device that reads only legacy.
- A device that publishes both profiles is known to read OMEMO 2 once its list entry carries a `label` with a `labelsig` its identity key made (XEP-0384 §5.3.1), or once content in OMEMO 2 from it was opened; an empty message is no proof. Some clients publish OMEMO 2 and cannot read it, and an older release of this app would hold what it gets. The proof is bound to owner, device ID and identity key and outlasts the label, since other clients drop labels. A server can strip a label, which keeps a new chat on legacy, but cannot make one. Our own label is "Haus" on every device. State without any proof record gets one, once, from the trusted devices of chats already in OMEMO 2.
- A device that reads only legacy and waits for review holds sends and never moves the chat. When a proven, trusted device keeps its key in the legacy list but is missing from the OMEMO 2 one, and it or the contact is verified, sends wait until it is listed again or `useOlderEncryption` records the user's choice. So a server cannot take a verified contact's chat to legacy unseen.
- Queued messages never written are sealed again in the chat's profile; ones that may have been written keep their exact bytes. An update queued while the chat was modern never leaves in the readable form legacy uses: a reaction is undone and an unsend fails, both visibly, and receipts and markers are dropped. Edits are encrypted in both. A room uses OMEMO 2 only and waits for a member whose device lacks it.
- Fingerprints are the 32-byte Curve25519 form; trust is bound to the full identity key, owner, profile and device ID. A decision covers the same key in both profiles. Accepted means encryption is allowed; verified records an out-of-band comparison.
- `DeviceTrustPolicy` decides about devices the user has not: a new one is `.automatic` unless its owner has a verified device, and otherwise `.undecided`. Verifying also makes the owner's automatic devices wait that were not listed beside the verified one, in its version, since a server may have hidden them. Rejecting or removing the verified device changes nothing for the next one; only accepting a waiting device without verifying it, with none verified and none left waiting, lets new ones in again. A changed key is always `.undecided`, also when it returns (A→B→A) or shows in the other profile. A rejected key stays rejected for its owner, under any device ID.
- A direct message from someone whose request is not accepted stays sealed, and nothing is looked up at their server. The one exception is an empty message from a member of a group the account is in: it may repair the session their group messages use. The app, the notification extension, the share extension and rooms share this one rule, known as Blind Trust Before Verification.
- `.automatic` is stored as `undecided` plus a flag, so a release without it asks about the device instead of failing or trusting it. That release drops the list of owners with a verified device; when it is missing, the owners of a rejected device are put back on it. Undecided devices without a changed key settle whenever the state is read.
- A rejected device is excluded from sends; its incoming ciphertext is never opened and becomes a quiet placeholder.
- Session repair rebuilds only the selected fingerprint's session and keeps the old one for delayed messages. Retiring an own device rereads the lists, checks the fingerprint in every profile before changing anything, and cannot wipe or stop the remote installation.
- `startOver` replaces an identity only with explicit confirmation, only for state the current key cannot open, and never reuses a retired device ID.

## Testing

```sh
swift test --package-path Packages/OMEMO
```

Tests await teardown and close every SQLite connection before deleting fixture files; never remove a database directory in a synchronous `defer` while a service still holds its store. The `*LabTests` suites skip unless their `HAUS_LAB_*` variables are set. `omemo-lab` refuses anything but generated localhost fixture accounts and an explicit trust flag. What they accept is harness policy, never the app's.
