-- Like v28, keep child references pointing at the original table names.
PRAGMA legacy_alter_table = ON;
ALTER TABLE accounts RENAME TO accounts_old;
PRAGMA legacy_alter_table = OFF;
CREATE TABLE accounts (
  account_id        TEXT PRIMARY KEY,                 -- UUID, never changes
  kind              TEXT NOT NULL CHECK (kind IN ('local','imap','proton','graph')),
  provider          TEXT NOT NULL CHECK (provider IN ('local_archive','proton_bridge','generic_imap','proton_api','microsoft_graph')),
  display_name      TEXT NOT NULL,
  state             TEXT NOT NULL CHECK (state IN ('active','paused','needs_attention','disconnected')),
  state_reason      TEXT,                             -- shown on the health surface
  config_generation INTEGER NOT NULL DEFAULT 1,       -- bumped when server, credentials or identity change
  sort_order        INTEGER NOT NULL,
  created_at        INTEGER NOT NULL,
  revision          INTEGER NOT NULL DEFAULT 1,
  restore_pending   INTEGER NOT NULL DEFAULT 0 CHECK (restore_pending IN (0,1))
                    CHECK (restore_pending = 0 OR state <> 'active')
) STRICT;
INSERT INTO accounts
  (account_id, kind, provider, display_name, state, state_reason,
   config_generation, sort_order, created_at, revision, restore_pending)
SELECT account_id, kind, provider, display_name, state, state_reason,
       config_generation, sort_order, created_at, revision, restore_pending FROM accounts_old;
DROP TABLE accounts_old;
CREATE UNIQUE INDEX accounts_one_local_archive ON accounts(provider)
  WHERE provider = 'local_archive';

PRAGMA legacy_alter_table = ON;
ALTER TABLE acquisition_sources RENAME TO acquisition_sources_old;
PRAGMA legacy_alter_table = OFF;
CREATE TABLE acquisition_sources (                    -- provenance, one row per time a source delivered these bytes
  source_id        INTEGER PRIMARY KEY AUTOINCREMENT,
  acquisition_id   INTEGER NOT NULL REFERENCES acquisitions(acquisition_id),
  account_id       TEXT NOT NULL REFERENCES accounts(account_id),
  source_kind      TEXT NOT NULL CHECK (source_kind IN ('imap_fetch','import_mbox','import_eml','send_attempt','proton_fetch','graph_fetch')), -- 'send_attempt' reserved: in the pilot, sent mail arrives through Sent sync
  source_ref       TEXT NOT NULL,                     -- e.g. occurrence id; import source path + sha256 + mailbox + offset (09); attempt id
  completeness     TEXT NOT NULL CHECK (completeness IN ('complete','truncated')),
  acquired_at      INTEGER NOT NULL
) STRICT;
INSERT INTO acquisition_sources
  (source_id, acquisition_id, account_id, source_kind, source_ref, completeness, acquired_at)
SELECT source_id, acquisition_id, account_id, source_kind, source_ref, completeness, acquired_at
  FROM acquisition_sources_old;
DROP TABLE acquisition_sources_old;
CREATE UNIQUE INDEX acquisition_import_identity
  ON acquisition_sources(account_id, source_kind, source_ref)
  WHERE source_kind IN ('import_mbox','import_eml');

CREATE UNIQUE INDEX acquisition_proton_fetch_identity
  ON acquisition_sources(account_id, source_ref) WHERE source_kind = 'proton_fetch';
CREATE UNIQUE INDEX acquisition_graph_fetch_identity
  ON acquisition_sources(account_id, source_ref) WHERE source_kind = 'graph_fetch';

CREATE TABLE graph_accounts (
  account_id TEXT PRIMARY KEY REFERENCES accounts(account_id),
  tenant TEXT NOT NULL,
  client TEXT NOT NULL,
  object_id TEXT NOT NULL,
  UNIQUE(tenant, object_id)
) STRICT;
ALTER TABLE mailboxes ADD COLUMN graph_cursor TEXT;
