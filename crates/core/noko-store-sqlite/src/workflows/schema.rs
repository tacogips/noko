//! Generation-15 workflow catalog schema.
#![forbid(unsafe_code)]

pub(crate) const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS catalog_authority (
    id           INTEGER PRIMARY KEY CHECK (id = 1),
    authority_id TEXT NOT NULL CHECK (length(authority_id) > 0 AND instr(CAST(authority_id AS BLOB), X'00') = 0),
    created_at   TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS workflows (
    id                     TEXT PRIMARY KEY NOT NULL
                           CHECK (
                               length(id) > 0
                               AND length(id) <= 128
                               AND length(CAST(id AS BLOB)) = length(id)
                               AND instr(CAST(id AS BLOB), X'00') = 0
                               AND substr(id, 1, 1) GLOB '[A-Za-z0-9]'
                               AND id NOT GLOB '*[^A-Za-z0-9._-]*'
                               AND instr(id, '..') = 0
                           ),
    definition_json        TEXT NOT NULL
                           CHECK (
                               length(definition_json) >= 2
                               AND json_valid(definition_json) = 1
                               AND json_type(definition_json) = 'object'
                           ),
    payloads_json          TEXT NOT NULL DEFAULT '{}'
                           CHECK (
                               length(payloads_json) >= 2
                               AND json_valid(payloads_json) = 1
                               AND json_type(payloads_json) = 'object'
                           ),
    digest                 TEXT NOT NULL
                           CHECK (
                               length(digest) = 64
                               AND length(CAST(digest AS BLOB)) = 64
                               AND digest NOT GLOB '*[^0-9a-f]*'
                           ),
    source_kind            TEXT NOT NULL
                           CHECK (source_kind IN ('user', 'package')),
    source_scope           TEXT
                           CHECK (source_scope IS NULL OR source_scope IN ('user', 'project')),
    source_store_root      TEXT,
    source_package         TEXT,
    source_package_version TEXT,
    active                 INTEGER NOT NULL DEFAULT 1
                           CHECK (active IN (0, 1)),
    revision               INTEGER NOT NULL DEFAULT 1
                           CHECK (revision >= 1),
    created_at             TEXT NOT NULL CHECK (length(created_at) > 0),
    updated_at             TEXT NOT NULL CHECK (length(updated_at) > 0),
    CHECK (
        (source_kind = 'user'
            AND source_scope IS NULL
            AND source_store_root IS NULL
            AND source_package IS NULL
            AND source_package_version IS NULL)
        OR
        (source_kind = 'package'
            AND source_scope IS NOT NULL AND source_scope IN ('user', 'project')
            AND source_store_root IS NOT NULL AND length(source_store_root) > 0 AND substr(source_store_root, 1, 1) = '/' AND instr(CAST(source_store_root AS BLOB), X'00') = 0
            AND source_package IS NOT NULL AND length(source_package) > 0 AND instr(CAST(source_package AS BLOB), X'00') = 0)
    )
) WITHOUT ROWID;

CREATE INDEX IF NOT EXISTS idx_workflows_package_owner
    ON workflows(source_scope, source_store_root, source_package)
    WHERE source_kind = 'package';

CREATE TABLE IF NOT EXISTS workflow_assets (
    workflow_id   TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    revision      INTEGER NOT NULL CHECK (revision >= 1),
    relative_path TEXT NOT NULL
                  CHECK (
                      length(relative_path) > 0
                      AND substr(relative_path, 1, 1) <> '/'
                      AND substr(relative_path, length(relative_path), 1) <> '/'
                      AND instr(relative_path, '//') = 0
                      AND instr(relative_path, char(92)) = 0
                      AND instr(CAST(relative_path AS BLOB), X'00') = 0
                      AND relative_path <> '.'
                      AND relative_path <> '..'
                      AND instr('/' || relative_path || '/', '/./') = 0
                      AND instr('/' || relative_path || '/', '/../') = 0
                  ),
    asset_kind    TEXT NOT NULL CHECK (asset_kind IN ('file', 'dir')),
    is_executable INTEGER NOT NULL DEFAULT 0 CHECK (is_executable IN (0, 1)),
    sha256        TEXT,
    content       BLOB,
    PRIMARY KEY (workflow_id, revision, relative_path),
    CHECK (
        (asset_kind = 'file'
            AND sha256 IS NOT NULL AND length(sha256) = 64 AND length(CAST(sha256 AS BLOB)) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
            AND content IS NOT NULL)
        OR
        (asset_kind = 'dir'
            AND is_executable = 0
            AND sha256 IS NULL
            AND content IS NULL)
    )
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS workflow_id_claims (
    workflow_id   TEXT PRIMARY KEY NOT NULL
                  CHECK (
                      length(workflow_id) > 0
                      AND length(workflow_id) <= 128
                      AND length(CAST(workflow_id AS BLOB)) = length(workflow_id)
                      AND instr(CAST(workflow_id AS BLOB), X'00') = 0
                      AND substr(workflow_id, 1, 1) GLOB '[A-Za-z0-9]'
                      AND workflow_id NOT GLOB '*[^A-Za-z0-9._-]*'
                      AND instr(workflow_id, '..') = 0
                  ),
    claim_tx_id   TEXT NOT NULL CHECK (length(claim_tx_id) > 0),
    source_scope  TEXT NOT NULL CHECK (source_scope IN ('user', 'project')),
    store_root    TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    package_name  TEXT NOT NULL CHECK (length(package_name) > 0 AND instr(CAST(package_name AS BLOB), X'00') = 0),
    created_at    TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS staged_sync_batches (
    sync_tx_id    TEXT PRIMARY KEY NOT NULL CHECK (length(sync_tx_id) > 0),
    store_scope   TEXT NOT NULL CHECK (store_scope IN ('user', 'project')),
    store_root    TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    intent_digest TEXT NOT NULL CHECK (length(intent_digest) = 64 AND length(CAST(intent_digest AS BLOB)) = 64 AND intent_digest NOT GLOB '*[^0-9a-f]*'),
    batch_json    TEXT NOT NULL CHECK (length(batch_json) >= 2 AND json_valid(batch_json) = 1 AND json_type(batch_json) = 'object'),
    created_at    TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS staged_sync_assets (
    sync_tx_id    TEXT NOT NULL REFERENCES staged_sync_batches(sync_tx_id) ON DELETE CASCADE,
    workflow_id   TEXT NOT NULL CHECK (length(workflow_id) > 0),
    relative_path TEXT NOT NULL
                  CHECK (
                      length(relative_path) > 0
                      AND substr(relative_path, 1, 1) <> '/'
                      AND substr(relative_path, length(relative_path), 1) <> '/'
                      AND instr(relative_path, '//') = 0
                      AND instr(relative_path, char(92)) = 0
                      AND instr(CAST(relative_path AS BLOB), X'00') = 0
                      AND relative_path <> '.'
                      AND relative_path <> '..'
                      AND instr('/' || relative_path || '/', '/./') = 0
                      AND instr('/' || relative_path || '/', '/../') = 0
                  ),
    asset_kind    TEXT NOT NULL CHECK (asset_kind IN ('file', 'dir')),
    is_executable INTEGER NOT NULL DEFAULT 0 CHECK (is_executable IN (0, 1)),
    sha256        TEXT,
    content       BLOB,
    PRIMARY KEY (sync_tx_id, workflow_id, relative_path),
    CHECK (
        (asset_kind = 'file'
            AND sha256 IS NOT NULL AND length(sha256) = 64 AND length(CAST(sha256 AS BLOB)) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
            AND content IS NOT NULL)
        OR
        (asset_kind = 'dir'
            AND is_executable = 0
            AND sha256 IS NULL
            AND content IS NULL)
    )
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS package_sync_state (
    store_scope        TEXT NOT NULL CHECK (store_scope IN ('user', 'project')),
    store_root         TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    lock_digest        TEXT NOT NULL CHECK (length(lock_digest) = 64 AND length(CAST(lock_digest AS BLOB)) = 64 AND lock_digest NOT GLOB '*[^0-9a-f]*'),
    last_sync_tx_id    TEXT NOT NULL CHECK (length(last_sync_tx_id) > 0),
    last_intent_digest TEXT NOT NULL CHECK (length(last_intent_digest) = 64 AND length(CAST(last_intent_digest AS BLOB)) = 64 AND last_intent_digest NOT GLOB '*[^0-9a-f]*'),
    synced_at          TEXT NOT NULL CHECK (length(synced_at) > 0),
    PRIMARY KEY (store_scope, store_root)
) WITHOUT ROWID;
"#;
