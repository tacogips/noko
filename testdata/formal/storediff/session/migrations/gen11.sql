-- Historical session tables from 87fe1e5; synthetic populated admission probe.
CREATE TABLE IF NOT EXISTS workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE IF NOT EXISTS workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE IF NOT EXISTS workflow_runtime_payload_refs (root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256));
CREATE TABLE IF NOT EXISTS work_attempts (session_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS work_cancellations (session_id TEXT PRIMARY KEY, pending INTEGER NOT NULL DEFAULT 0, pending_handover INTEGER NOT NULL DEFAULT 0);
INSERT INTO workflow_runtime_snapshots VALUES ('1','1',NULL,'{}');
INSERT INTO workflow_runtime_payloads VALUES ('1','1',X'01'),('1','2',X'02');
INSERT INTO workflow_runtime_executions VALUES ('1',0,'1','1');
INSERT INTO workflow_runtime_payload_refs VALUES ('1','1','2');
PRAGMA user_version=11;
