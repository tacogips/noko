-- Session schema from commit 0c8865de45c08f071287d0ed974225b4b38010dc.

CREATE TABLE IF NOT EXISTS workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE IF NOT EXISTS workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE IF NOT EXISTS workflow_runtime_payload_refs (root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256));
CREATE TABLE IF NOT EXISTS workflow_execution_owners (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow_name TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_execution_admissions (
    session_id TEXT PRIMARY KEY NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE,
    version INTEGER NOT NULL CHECK(version = 1),
    admission_json BLOB NOT NULL CHECK(typeof(admission_json) = 'blob' AND length(admission_json) BETWEEN 2 AND 8388608)
);
CREATE TRIGGER IF NOT EXISTS workflow_execution_admission_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_admissions WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_review_receipts (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, receipt_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TABLE IF NOT EXISTS workflow_review_stages (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, execution_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TRIGGER IF NOT EXISTS workflow_execution_owner_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_owners WHERE session_id=OLD.session_id; END;
CREATE TRIGGER IF NOT EXISTS workflow_review_receipt_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_review_receipts WHERE session_id=OLD.session_id; END;
CREATE TRIGGER IF NOT EXISTS workflow_review_stage_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_review_stages WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS work_attempts (session_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS work_cancellations (session_id TEXT PRIMARY KEY, pending INTEGER NOT NULL DEFAULT 0, pending_handover INTEGER NOT NULL DEFAULT 0);

INSERT INTO workflow_runtime_snapshots VALUES ('1','1',NULL,'{}');
INSERT INTO workflow_runtime_payloads VALUES ('1','1',X'01'),('1','2',X'02');
INSERT INTO workflow_runtime_executions VALUES ('1',0,'1','1');
INSERT INTO workflow_runtime_payload_refs VALUES ('1','1','2');
PRAGMA user_version=13;
