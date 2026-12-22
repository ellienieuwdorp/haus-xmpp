-- Synthetic store from v0.1.0-19 (6d0d182c). Extract Packages/MessageStore and Packages/XMPPProtocol with
-- git archive v0.1.0-19, load schema-27.sql into SQLite, open with MessageStore(schema: .asIs), acquire the
-- transport lease, call upgradeSchema(), close and run sqlite3 .dump. Append the database's PRAGMA user_version.
PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE chats (
    account_id TEXT NOT NULL, id TEXT NOT NULL, title TEXT NOT NULL,
    pinned INTEGER NOT NULL DEFAULT 0, avatar_hash TEXT, notification_level TEXT NOT NULL DEFAULT 'all' CHECK(notification_level IN ('all','mentions')), muted_until REAL, room_nickname TEXT, draft TEXT, request REAL, room_name TEXT, room_subject TEXT, bookmark INTEGER, PRIMARY KEY(account_id, id)
);
INSERT INTO chats VALUES('ellie@example.org','bob@example.org','Bob',0,NULL,'all',NULL,NULL,NULL,NULL,NULL,NULL,NULL);
INSERT INTO chats VALUES('ellie@example.org','team@rooms.example.org','Team',0,NULL,'all',NULL,'Ellie',NULL,NULL,NULL,NULL,NULL);
CREATE TABLE messages (
    account_id TEXT NOT NULL, id TEXT NOT NULL, chat_id TEXT NOT NULL,
    sender_id TEXT NOT NULL, body TEXT NOT NULL, sent_at REAL NOT NULL,
    outgoing INTEGER NOT NULL, starred INTEGER NOT NULL DEFAULT 0, reply_json TEXT, encryption_profile TEXT, wire_id TEXT, wire_id_authenticated INTEGER NOT NULL DEFAULT 0, unreadable_reason TEXT, stanza_id TEXT, mentions_account INTEGER NOT NULL DEFAULT 0, time_source TEXT,
    PRIMARY KEY(account_id, id),
    FOREIGN KEY(account_id, chat_id) REFERENCES chats(account_id, id)
);
INSERT INTO messages VALUES('ellie@example.org','old-0','bob@example.org','bob@example.org','before 0',1790000000.0,0,0,NULL,'legacy',NULL,0,NULL,NULL,0,NULL);
INSERT INTO messages VALUES('ellie@example.org','old-1','bob@example.org','ellie@example.org','before 1',1790000001.0,1,0,NULL,'legacy',NULL,0,NULL,NULL,0,NULL);
INSERT INTO messages VALUES('ellie@example.org','old-2','bob@example.org','bob@example.org','before 2',1790000002.0,0,0,NULL,'legacy',NULL,0,NULL,NULL,0,NULL);
INSERT INTO messages VALUES('ellie@example.org','group-0','team@rooms.example.org','carol@example.org','in the group',1790000003.0,0,0,NULL,'modern',NULL,0,NULL,NULL,0,NULL);
CREATE TABLE encryption_state (
    account_id TEXT PRIMARY KEY, revision INTEGER NOT NULL, snapshot BLOB NOT NULL
, sealed_account TEXT, device_id INTEGER);
CREATE TABLE encrypted_outbox (
    account_id TEXT NOT NULL, message_id TEXT NOT NULL, wire BLOB NOT NULL,
    PRIMARY KEY(account_id,message_id),
    FOREIGN KEY(account_id,message_id) REFERENCES messages(account_id,id)
);
CREATE TABLE encrypted_inbox (
    account_id TEXT NOT NULL, sender TEXT NOT NULL, digest TEXT NOT NULL, message_id TEXT,
    PRIMARY KEY(account_id,sender,digest)
);
CREATE TABLE pending_encrypted_inbox (
    account_id TEXT NOT NULL, sender TEXT NOT NULL, digest TEXT NOT NULL, wire BLOB NOT NULL, reason TEXT NOT NULL DEFAULT 'trustPending',
    PRIMARY KEY(account_id,sender,digest)
);
CREATE TABLE outbox (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL, message_id TEXT NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('queued','submitting','unconfirmed','failed','serverAccepted')),
    attempt_id TEXT, rejection TEXT, returned INTEGER NOT NULL DEFAULT 0, returned_at REAL, retry_at REAL, UNIQUE(account_id,message_id),
    FOREIGN KEY(account_id,message_id) REFERENCES messages(account_id,id)
);
CREATE TABLE stream_management (
    account_id TEXT PRIMARY KEY, revision INTEGER NOT NULL, snapshot BLOB NOT NULL
);
CREATE TABLE archive_checkpoints (
    account_id TEXT NOT NULL, archive_id TEXT NOT NULL, revision INTEGER NOT NULL, cursor TEXT NOT NULL, stamp REAL,
    PRIMARY KEY(account_id,archive_id)
);
INSERT INTO archive_checkpoints VALUES('ellie@example.org','ellie@example.org',1,'archive-cursor-1',1790000002.0);
CREATE TABLE outgoing_updates (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, id TEXT NOT NULL,
    kind TEXT NOT NULL, chat_id TEXT NOT NULL, target_message_id TEXT, target_wire_id TEXT,
    reactions_json TEXT, created_at REAL NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('queued','submitting','unconfirmed','failed','serverAccepted')),
    attempt_id TEXT, wire BLOB, rejection TEXT, returned INTEGER NOT NULL DEFAULT 0, UNIQUE(account_id,id),
    FOREIGN KEY(account_id,target_message_id) REFERENCES messages(account_id,id)
);
CREATE TABLE message_events (
    account_id TEXT NOT NULL, actor_id TEXT NOT NULL, id TEXT NOT NULL,
    chat_id TEXT NOT NULL, target_wire_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('reaction','retraction','correction','delivered','displayed')),
    payload_json TEXT NOT NULL, updated_at REAL NOT NULL,
    PRIMARY KEY(account_id,actor_id,id)
);
CREATE TABLE account_preferences (account_id TEXT PRIMARY KEY, previews INTEGER NOT NULL DEFAULT 1, delivery_receipts INTEGER NOT NULL DEFAULT 1, read_receipts INTEGER NOT NULL DEFAULT 1, last_seen INTEGER NOT NULL DEFAULT 1, reaction_alerts INTEGER NOT NULL DEFAULT 1);
CREATE TABLE notification_candidates (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, message_id TEXT NOT NULL,
    UNIQUE(account_id,message_id),
    FOREIGN KEY(account_id,message_id) REFERENCES messages(account_id,id)
);
CREATE TABLE group_message_references (
    account_id TEXT NOT NULL, room TEXT NOT NULL, message_id TEXT NOT NULL, stanza_id TEXT NOT NULL,
    PRIMARY KEY(account_id,message_id), FOREIGN KEY(account_id,message_id) REFERENCES messages(account_id,id) ON DELETE CASCADE
);
CREATE TABLE group_ciphertext_messages (
    account_id TEXT NOT NULL, sender TEXT NOT NULL, digest TEXT NOT NULL, message_id TEXT NOT NULL,
    PRIMARY KEY(account_id,sender,digest), FOREIGN KEY(account_id,message_id) REFERENCES messages(account_id,id) ON DELETE CASCADE
);
CREATE TABLE archive_rejections (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, archive_id TEXT NOT NULL,
    message_id TEXT NOT NULL, reason TEXT NOT NULL, UNIQUE(account_id,archive_id,message_id)
);
CREATE TABLE attachments (
    account_id TEXT NOT NULL, message_id TEXT NOT NULL, name TEXT NOT NULL, media_type TEXT NOT NULL,
    size INTEGER NOT NULL, width INTEGER, height INTEGER, hash TEXT NOT NULL, cipher_hash TEXT,
    secret BLOB NOT NULL, url TEXT, upload_state TEXT CHECK(upload_state IN ('pending','uploaded')), task_id INTEGER, sealed_account TEXT,
    PRIMARY KEY(account_id, message_id),
    FOREIGN KEY(account_id, message_id) REFERENCES messages(account_id, id)
);
CREATE TABLE archive_backfill (
    account_id TEXT NOT NULL, archive_id TEXT NOT NULL, revision INTEGER NOT NULL,
    oldest_id TEXT NOT NULL, complete INTEGER NOT NULL DEFAULT 0 CHECK(complete IN (0,1)),
    PRIMARY KEY(account_id, archive_id)
);
CREATE TABLE pending_notification_candidates (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, sender TEXT NOT NULL, digest TEXT NOT NULL,
    chat_id TEXT NOT NULL, sent_at REAL NOT NULL, UNIQUE(account_id,sender,digest),
    FOREIGN KEY(account_id,sender,digest) REFERENCES pending_encrypted_inbox(account_id,sender,digest) ON DELETE CASCADE
);
CREATE TABLE chat_read_state (
    account_id TEXT NOT NULL, chat_id TEXT NOT NULL,
    read_sent_at REAL NOT NULL, read_message_id TEXT NOT NULL,
    publish_pending INTEGER NOT NULL DEFAULT 0 CHECK(publish_pending IN (0,1)),
    published_stanza_id TEXT,
    PRIMARY KEY(account_id, chat_id)
);
INSERT INTO chat_read_state VALUES('ellie@example.org','bob@example.org',1790000001.0,'old-1',1,NULL);
CREATE TABLE read_baselines (
    account_id TEXT NOT NULL, archive_id TEXT NOT NULL, sent_at REAL NOT NULL,
    PRIMARY KEY(account_id, archive_id)
);
CREATE TABLE reaction_notification_candidates (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, chat_id TEXT NOT NULL,
    actor_id TEXT NOT NULL, target_message_id TEXT NOT NULL, reactions_json TEXT NOT NULL, reacted_at REAL NOT NULL,
    UNIQUE(account_id,chat_id,actor_id,target_message_id),
    FOREIGN KEY(account_id,target_message_id) REFERENCES messages(account_id,id) ON DELETE CASCADE
);
CREATE TABLE reaction_notifications_posted (
    account_id TEXT NOT NULL, chat_id TEXT NOT NULL, actor_id TEXT NOT NULL, target_message_id TEXT NOT NULL,
    reactions_json TEXT NOT NULL,
    PRIMARY KEY(account_id,chat_id,actor_id,target_message_id),
    FOREIGN KEY(account_id,target_message_id) REFERENCES messages(account_id,id) ON DELETE CASCADE
);
CREATE TABLE archive_gaps (
    account_id TEXT NOT NULL, archive_id TEXT NOT NULL, cursor TEXT NOT NULL, since REAL, detected_at REAL NOT NULL,
    PRIMARY KEY(account_id, archive_id, cursor)
);
CREATE TABLE retired_own_devices (
    account_id TEXT NOT NULL, profile TEXT NOT NULL CHECK(profile IN ('legacy','modern')), device_id INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','removed','reclaimed')),
    PRIMARY KEY(account_id, profile, device_id)
);
CREATE TABLE message_link_previews (
    account_id TEXT NOT NULL, message_id TEXT NOT NULL, url TEXT NOT NULL, title TEXT, summary TEXT,
    image_data BLOB, image_type TEXT, image_alt TEXT, source TEXT NOT NULL CHECK(source IN ('sender','own')),
    PRIMARY KEY(account_id, message_id),
    FOREIGN KEY(account_id, message_id) REFERENCES messages(account_id, id) ON DELETE CASCADE
);
CREATE TABLE link_preview_cache (
    account_id TEXT NOT NULL, url TEXT NOT NULL, fetched_at REAL NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('ok','failed')), title TEXT, summary TEXT, image_alt TEXT,
    image_path TEXT, image_width INTEGER, image_height INTEGER,
    PRIMARY KEY(account_id, url)
);
CREATE TABLE contact_links (
    generation INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL, jid TEXT NOT NULL, contact_identifier TEXT NOT NULL,
    source TEXT NOT NULL CHECK(source IN ('picker','im_address','created')),
    display_name TEXT, image_hash TEXT, use_contact_photo INTEGER NOT NULL DEFAULT 0,
    reachable INTEGER NOT NULL DEFAULT 0, linked_at REAL NOT NULL, checked_at REAL,
    UNIQUE(account_id, jid)
);
CREATE TABLE peer_names (
    account_id TEXT NOT NULL, source TEXT NOT NULL, jid TEXT NOT NULL, name TEXT NOT NULL,
    PRIMARY KEY(account_id, source, jid)
) WITHOUT ROWID;
CREATE INDEX timeline ON messages(account_id, chat_id, sent_at, id);
CREATE INDEX outbox_queue ON outbox(account_id,state,sequence);
CREATE INDEX authenticated_message_wire ON messages(account_id,chat_id,wire_id) WHERE wire_id_authenticated=1;
CREATE INDEX message_wire ON messages(account_id,chat_id,wire_id);
CREATE INDEX outgoing_update_queue ON outgoing_updates(account_id,state,sequence);
CREATE INDEX event_target ON message_events(account_id,chat_id,target_wire_id,kind,actor_id,updated_at,id);
CREATE INDEX group_reference_target ON group_message_references(account_id,room,stanza_id);
CREATE INDEX message_stanza ON messages(account_id,chat_id,stanza_id) WHERE stanza_id IS NOT NULL;
CREATE INDEX link_preview_cache_age ON link_preview_cache(account_id,fetched_at);
CREATE INDEX retractions ON message_events(account_id) WHERE kind='retraction';
COMMIT;
PRAGMA user_version=35;
