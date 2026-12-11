PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE definition_history_heads(key TEXT PRIMARY KEY, revision INTEGER NOT NULL, head_version INTEGER NOT NULL,
  retained_generations INTEGER, updated_at TEXT NOT NULL);
CREATE TABLE definition_history_versions(key TEXT NOT NULL, version INTEGER NOT NULL, created_at TEXT NOT NULL,
  content_sha256 TEXT NOT NULL, byte_count INTEGER NOT NULL,
  encoding TEXT NOT NULL CHECK (encoding IN ('head','full','delta','external')),
  anchor_version INTEGER, codec TEXT NOT NULL CHECK (codec IN ('none','zlib')),
  detached INTEGER NOT NULL DEFAULT 0, blob BLOB, PRIMARY KEY (key, version));
CREATE TABLE definition_heads (
  workflow_name TEXT PRIMARY KEY, current_version_id TEXT NOT NULL, last_file_version_id TEXT NOT NULL,
  revision INTEGER NOT NULL, source_directory TEXT NOT NULL, source_scope TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE definition_change_audit (
  created_order INTEGER PRIMARY KEY AUTOINCREMENT, audit_id TEXT NOT NULL UNIQUE,
  workflow_name TEXT NOT NULL, operation TEXT NOT NULL, version_id TEXT NOT NULL,
  previous_version_id TEXT, target_node_id TEXT, target_field TEXT, before_digest TEXT,
  after_digest TEXT NOT NULL, diff_json TEXT NOT NULL, reason TEXT NOT NULL CHECK (length(trim(reason)) > 0),
  evidence_refs_json TEXT NOT NULL, actor_kind TEXT NOT NULL, actor_id TEXT,
  approval_state TEXT NOT NULL, overwritten_changes_json TEXT, created_at TEXT NOT NULL);
CREATE TABLE definition_version_pins(
  workflow_name TEXT NOT NULL, history_version INTEGER NOT NULL, session_store_root TEXT NOT NULL,
  session_id TEXT NOT NULL, created_at TEXT NOT NULL,
  PRIMARY KEY(session_store_root, session_id, workflow_name));
CREATE TABLE definition_retention_guard(id INTEGER PRIMARY KEY CHECK(id = 1));
CREATE TABLE definition_store_state(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE definition_version_identities(
  version_id TEXT PRIMARY KEY, workflow_name TEXT NOT NULL, history_version INTEGER NOT NULL,
  created_at TEXT NOT NULL, UNIQUE(workflow_name, history_version));
CREATE TABLE definition_versions (
  version_id TEXT PRIMARY KEY, workflow_name TEXT NOT NULL, parent_version_id TEXT,
  document_digest TEXT NOT NULL, operation TEXT NOT NULL, source_directory TEXT NOT NULL,
  source_scope TEXT NOT NULL, provenance TEXT NOT NULL, actor_kind TEXT NOT NULL,
  actor_id TEXT, created_at TEXT NOT NULL, history_version INTEGER NOT NULL,
  UNIQUE(workflow_name, history_version));
CREATE TABLE workflow_runtime_snapshots (
  workflow_execution_id TEXT PRIMARY KEY,
  session_json BLOB NOT NULL CHECK (json_valid(session_json, 8)),
  root_output_json BLOB CHECK (root_output_json IS NULL OR json_valid(root_output_json, 8)),
  diagnostics_json BLOB NOT NULL CHECK (json_valid(diagnostics_json, 8)),
  loop_evidence_json BLOB CHECK (loop_evidence_json IS NULL OR json_valid(loop_evidence_json, 8)),
  loop_summary_json BLOB CHECK (loop_summary_json IS NULL OR json_valid(loop_summary_json, 8)),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  workflow_id TEXT NOT NULL GENERATED ALWAYS AS (json_extract(session_json, '$.workflowId')) STORED,
  session_status TEXT NOT NULL GENERATED ALWAYS AS (json_extract(session_json, '$.status')) STORED,
  parent_session_id TEXT GENERATED ALWAYS AS (json_extract(session_json, '$.parentSessionId')) STORED,
  root_session_id TEXT NOT NULL GENERATED ALWAYS AS (
    COALESCE(json_extract(session_json, '$.rootSessionId'), workflow_execution_id)
  ) STORED
);
INSERT INTO workflow_runtime_snapshots VALUES('scheduled-sleep-session-1',X'dc02e2c70c696e7374616e63654b696e647764656661756c749773657373696f6e4964c7197363686564756c65642d736c6565702d73657373696f6e2d31c710646566696e6974696f6e536f75726365dc0102c70c776f726b666c6f774e616d65c70f7363686564756c65642d736c656570a7736f7572636550617468c8705c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f77735c2f7363686564756c65642d736c656570476b696e644766696c65b7736f7572636553636f70656764697265637467646967657374c74065653739633463633266363162353630653365363532663032376364646466383537373930623731616433666636383936303734653861633834633663313835a7776f726b666c6f774964c70f7363686564756c65642d736c656570c7145f7269656c6143616e6f6e6963616c5772697465c72442393433324431372d434138372d343735382d393344322d413236424232353042413130c715696e7374616e6365436f6e66696775726174696f6e0cc70d63757272656e745374657049644777616974c70e72657669657746696e64696e67730b97757064617465644174c718323032362d31322d30345432333a34393a30382e3437325ac70d726f6f7453657373696f6e4964c7197363686564756c65642d736c6565702d73657373696f6e2d31c7165f7269656c61457865637574696f6e53746f7261676547726f7773b7656e7472795374657049644777616974c713656666656374697665537465704275646765741335677374617475737772756e6e696e67c7175f7269656c614e6577457865637574696f6e436f756e74133197637265617465644174c718323032362d31322d30345432333a34393a30382e3433355ac710696e7374616e63654964656e746974797764656661756c74',NULL,X'0b',NULL,NULL,'2026-12-04T23:49:08.435Z','2026-12-04T23:49:08.472Z');
CREATE TABLE workflow_startup_identity_schema (name TEXT PRIMARY KEY, version INTEGER NOT NULL);
INSERT INTO workflow_startup_identity_schema VALUES('runtime_startup_identities',1);
INSERT INTO workflow_startup_identity_schema VALUES('cli_startup_identities',1);
CREATE TABLE runtime_startup_identities (
  session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL,
  execution_ids_json TEXT NOT NULL
    CHECK(json_valid(execution_ids_json) AND json_type(execution_ids_json)='array'));
INSERT INTO runtime_startup_identities VALUES('scheduled-sleep-session-1','scheduled-sleep','["wait-attempt-1-exec-1"]');
CREATE TABLE workflow_nested_invocations (
  invocation_key TEXT PRIMARY KEY,
  reservation_json BLOB NOT NULL CHECK (json_valid(reservation_json, 8)),
  child_terminal_json BLOB CHECK (child_terminal_json IS NULL OR json_valid(child_terminal_json, 8)),
  parent_message_json BLOB CHECK (parent_message_json IS NULL OR json_valid(parent_message_json, 8)),
  recovery_reason TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
, abandoned_at TEXT);
CREATE TABLE workflow_runtime_payloads (
  id INTEGER PRIMARY KEY,
  root_session_id TEXT NOT NULL,
  digest TEXT NOT NULL,
  bytes BLOB NOT NULL CHECK (json_valid(bytes, 8)),
  byte_count INTEGER NOT NULL,
  UNIQUE(root_session_id, digest)
);
INSERT INTO workflow_runtime_payloads VALUES(1,'scheduled-sleep-session-1','6933492a256a51bc5a25d9f68ecdcda506a1f1d2c19332efa1ba9f93712ca7ef',X'dc064fc7155f7269656c61486973746f7279436f6e7472616374dc0144b7696e707574446967657374c74065343333303463646333386661643630306566306535346633333739323364613061626331613164383237633137326339376136306137303862663434386236c70d7061796c6f6164446967657374c74062613639303338323664336238313632313663336436383538633130303330383235656532393466326230663264356566366630623265373764303963323964c70f7661726961626c6573446967657374c74034343133366661333535623336373861313134366164313666376538363439653934666234666332316665373765383331306330363066363163616166663861c70e776f726b666c6f77446967657374c7403334323762643730386331386436376531313231656530353532636664636232636632653238303461633738343465336538636235633566346235646163353097617267756d656e74730cc70f667265736850726f6d707454657874c74b4d696e696d616c20776f726b666c6f7720746861742070617573657320776974682061207363686564756c656420736c656570206e6f6465206265666f726520636f6e74696e75696e672ec70f6d65726765645661726961626c6573dc01d5b75f7269656c61496e707574cc69c710636f6d6d756e69636174696f6e4964730b876d657373616765730bc70d736f75726365537465704964730b677374657049644777616974c713776f726b666c6f77457865637574696f6e4964c7197363686564756c65642d736c6565702d73657373696f6e2d31c711617661696c61626c654d656d6f72696573cc10476e6f64650b87776f726b666c6f770bc7116d656d6f7279436f6d6d616e6448656c7007676e6f646549644777616974876e6f64654b696e6467776f726b6572c71072756e74696d655661726961626c6573cc77b75f7269656c61496e707574cc69c710636f6d6d756e69636174696f6e4964730b876d657373616765730bc70d736f75726365537465704964730b677374657049644777616974c713776f726b666c6f77457865637574696f6e4964c7197363686564756c65642d736c6565702d73657373696f6e2d31c713776f726b666c6f774465736372697074696f6ec74b4d696e696d616c20776f726b666c6f7720746861742070617573657320776974682061207363686564756c656420736c656570206e6f6465206265666f726520636f6e74696e75696e672ea7776f726b666c6f774964c70f7363686564756c65642d736c656570a770726f6d707454657874c74b4d696e696d616c20776f726b666c6f7720746861742070617573657320776974682061207363686564756c656420736c656570206e6f6465206265666f726520636f6e74696e75696e672ec711726573756d656450726f6d707454657874c74b4d696e696d616c20776f726b666c6f7720746861742070617573657320776974682061207363686564756c656420736c656570206e6f6465206265666f726520636f6e74696e75696e672ec71073797374656d50726f6d707454657874d801d252756e74696d65207661726961626c65732061726520617661696c61626c6520756e646572206072756e74696d655661726961626c6573602e205573652074686973204a534f4e2061732074686520617574686f72697461746976652072756e74696d655661726961626c6573206f626a6563743a5c6e60247269656c61456c696465644b65797360206c69737473206d657373616765207061796c6f6164206b6579732077686f73652076616c75657320657175616c2074686520746f702d6c6576656c2072756e74696d655661726961626c657320656e747279206f66207468652073616d65206e616d653b2060247269656c6153616d6541736020706f696e747320746f20616e206964656e746963616c207061796c6f616420656c7365776865726520696e2074686973206f626a6563742e5c6e7b5c225f7269656c61496e7075745c223a7b5c22636f6d6d756e69636174696f6e4964735c223a5b5d2c5c226d657373616765735c223a5b5d2c5c22736f75726365537465704964735c223a5b5d2c5c227374657049645c223a5c22776169745c222c5c22776f726b666c6f77457865637574696f6e49645c223a5c227363686564756c65642d736c6565702d73657373696f6e2d315c227d7d',1699);
INSERT INTO workflow_runtime_payloads VALUES(2,'scheduled-sleep-session-1','3e4ed4c97d2492bc25635db93ad73707b653620e994d0a1c865e4b26594f0b08',X'dc015dc7115f7269656c615061796c6f616452656673cb42c7403639333334393261323536613531626335613235643966363865636463646135303661316631643263313933333265666131626139663933373132636137656677617474656d7074133197637265617465644174c718323032362d31322d30345432333a34393a30382e3437325ab7657865637574696f6e4964c715776169742d617474656d70742d312d657865632d31c70d696e707574536e617073686f74cc54c710247269656c615061796c6f6164526566c74036393333343932613235366135316263356132356439663638656364636461353036613166316432633139333332656661316261396639333731326361376566676e6f6465496497776169742d6e6f6465677374617475737772756e6e696e6767737465704964477761697497757064617465644174c718323032362d31322d30345432333a34393a30382e3437325a',378);
CREATE TABLE workflow_runtime_payload_refs (
  root_session_id TEXT NOT NULL,
  parent_digest TEXT NOT NULL,
  digest TEXT NOT NULL,
  PRIMARY KEY(root_session_id, parent_digest, digest)
) WITHOUT ROWID;
INSERT INTO workflow_runtime_payload_refs VALUES('scheduled-sleep-session-1','3e4ed4c97d2492bc25635db93ad73707b653620e994d0a1c865e4b26594f0b08','6933492a256a51bc5a25d9f68ecdcda506a1f1d2c19332efa1ba9f93712ca7ef');
CREATE TABLE workflow_runtime_executions (
  workflow_execution_id TEXT NOT NULL REFERENCES workflow_runtime_snapshots(workflow_execution_id) ON DELETE CASCADE,
  ordinal INTEGER NOT NULL,
  execution_id TEXT NOT NULL,
  root_session_id TEXT NOT NULL,
  payload_digest TEXT NOT NULL,
  PRIMARY KEY(workflow_execution_id, ordinal)
) WITHOUT ROWID;
INSERT INTO workflow_runtime_executions VALUES('scheduled-sleep-session-1',0,'wait-attempt-1-exec-1','scheduled-sleep-session-1','3e4ed4c97d2492bc25635db93ad73707b653620e994d0a1c865e4b26594f0b08');
CREATE TABLE workflow_nested_invocation_refs (
  invocation_key TEXT NOT NULL,
  role TEXT NOT NULL,
  ordinal INTEGER NOT NULL,
  root_session_id TEXT NOT NULL,
  digest TEXT NOT NULL,
  PRIMARY KEY(invocation_key, role, ordinal)
) WITHOUT ROWID;
CREATE TABLE bots (
  bot_id TEXT PRIMARY KEY,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  name TEXT GENERATED ALWAYS AS (json_extract(record_json, '$.name')) STORED,
  paused INTEGER GENERATED ALWAYS AS (json_extract(record_json, '$.paused')) STORED,
  updated_at TEXT NOT NULL
);
CREATE TABLE bot_session_links (
  session_id TEXT PRIMARY KEY,
  bot_id TEXT NOT NULL,
  source TEXT NOT NULL,
  source_ref TEXT,
  linked_at TEXT NOT NULL
);
CREATE TABLE bot_list_state (
  bot_id TEXT NOT NULL,
  item_kind TEXT NOT NULL,
  item_id TEXT NOT NULL,
  state_json BLOB NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (bot_id, item_kind, item_id)
);
CREATE TABLE bot_suggestions (
  suggestion_id TEXT PRIMARY KEY,
  bot_id TEXT NOT NULL,
  record_json BLOB NOT NULL,
  status TEXT GENERATED ALWAYS AS (json_extract(record_json, '$.status')) STORED,
  created_at TEXT NOT NULL
);
CREATE TABLE bot_job_runs (
  bot_id TEXT NOT NULL,
  job TEXT NOT NULL,
  period_key TEXT NOT NULL,
  status TEXT NOT NULL,
  session_id TEXT,
  detail TEXT,
  started_at TEXT NOT NULL,
  finished_at TEXT,
  PRIMARY KEY (bot_id, job, period_key)
);
CREATE TABLE bot_memory_changes (
  change_id TEXT PRIMARY KEY,
  bot_id TEXT NOT NULL,
  record_json BLOB NOT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE activity_events (
  session_id TEXT NOT NULL,
  seq INTEGER NOT NULL,
  execution_id TEXT,
  at TEXT NOT NULL,
  kind TEXT NOT NULL,
  payload_json BLOB NOT NULL,
  PRIMARY KEY (session_id, seq)
) WITHOUT ROWID;
INSERT INTO activity_events VALUES('scheduled-sleep-session-1',1,'wait-attempt-1-exec-1','2026-12-04T23:49:08.472Z','stepStarted',X'cc2e676e6f6465496497776169742d6e6f6465c70e7265717565737465644d6f64656c07677374657049644777616974');
CREATE TABLE activity_state (
  session_id TEXT PRIMARY KEY,
  state_json BLOB NOT NULL,
  last_seq INTEGER NOT NULL,
  first_retained_seq INTEGER NOT NULL,
  source TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
INSERT INTO activity_state VALUES('scheduled-sleep-session-1',X'dc011787636f6d6d616e64730bc70d636f6e6669674f7074696f6e730bc71263757272656e74457865637574696f6e4964c715776169742d617474656d70742d312d657865632d31c70d63757272656e744e6f6465496497776169742d6e6f6465c70d63757272656e745374657049644777616974b76c6173744576656e744174c5103831383132303934382e343731383835c71170656e64696e67526571756573744964730b57706c616e730bc70e7265717565737465644d6f64656c0767736f757263657773657373696f6e977375626167656e74730b97746f6f6c43616c6c730bca115f6a6f75726e616c4d61784576656e74734332303030ca175f6a6f75726e616c4d61785061796c6f616442797465734338313932',1,1,'session','2026-12-04T23:49:08.472Z');
CREATE TABLE activity_requests (
  request_id TEXT PRIMARY KEY,
  session_id TEXT NOT NULL,
  execution_id TEXT,
  tool_call_id TEXT,
  title TEXT,
  options_json BLOB NOT NULL,
  status TEXT NOT NULL,
  outcome_option_id TEXT,
  resolved_by TEXT,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  resolved_at TEXT
);
CREATE TABLE provider_instances (
  instance_id TEXT PRIMARY KEY,
  record_json BLOB NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE TABLE provider_reports (
  instance_id TEXT PRIMARY KEY,
  report_json BLOB NOT NULL,
  observed_at TEXT NOT NULL
);
CREATE TABLE workflow_messages (
  workflow_execution_id TEXT NOT NULL,
  communication_id TEXT NOT NULL,
  from_step_id TEXT,
  to_step_id TEXT,
  routing_scope TEXT NOT NULL,
  delivery_kind TEXT NOT NULL,
  source_step_execution_id TEXT NOT NULL,
  transition_condition TEXT,
  payload_json BLOB NOT NULL CHECK (json_valid(payload_json, 8)),
  artifact_refs_json BLOB NOT NULL CHECK (json_valid(artifact_refs_json, 8)),
  lifecycle_status TEXT NOT NULL,
  created_order INTEGER NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (workflow_execution_id, communication_id)
);
CREATE TABLE workflow_message_payload_index (
  workflow_execution_id TEXT NOT NULL,
  communication_id TEXT NOT NULL,
  key TEXT NOT NULL,
  value_type TEXT NOT NULL,
  string_value TEXT,
  number_value REAL,
  bool_value INTEGER,
  PRIMARY KEY (workflow_execution_id, communication_id, key),
  FOREIGN KEY (workflow_execution_id, communication_id)
    REFERENCES workflow_messages (workflow_execution_id, communication_id)
    ON DELETE CASCADE
);
CREATE TABLE cli_workflow_sessions (
  session_id TEXT PRIMARY KEY,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  updated_at TEXT NOT NULL,
  workflow_name TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.workflowName')) STORED,
  workflow_id TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.session.workflowId')) STORED,
  status TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.session.status')) STORED
);
INSERT INTO cli_workflow_sessions VALUES('scheduled-sleep-session-1',X'dc0290a77265736f6c7574696f6edc0124c715776f726b666c6f77446566696e6974696f6e446972c85f5c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f7773c712696e636c756465446561637469766174656402c70c776f726b666c6f774e616d65c70f7363686564756c65642d736c6565705773636f706567646972656374c710776f726b696e674469726563746f7279c8575c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f776f726b7370616365c70e73657373696f6e53746f726167659763616e6f6e6963616cc71072756e74696d655661726961626c65730c7773657373696f6ecc70677374617475737772756e6e696e679773657373696f6e4964c7197363686564756c65642d736c6565702d73657373696f6e2d3197757064617465644174c714323032362d31322d30345432333a34393a30385aa7776f726b666c6f774964c70f7363686564756c65642d736c656570c7106d6f636b5363656e6172696f50617468c8845c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f77735c2f7363686564756c65642d736c6565705c2f6d6f636b2d7363656e6172696f2e6a736f6ec70c776f726b666c6f774e616d65c70f7363686564756c65642d736c656570','2026-12-04T23:49:08.472Z');
CREATE TABLE cli_startup_identities (
  session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL,
  execution_ids_json TEXT NOT NULL
    CHECK(json_valid(execution_ids_json) AND json_type(execution_ids_json)='array'));
INSERT INTO cli_startup_identities VALUES('scheduled-sleep-session-1','scheduled-sleep','["wait-attempt-1-exec-1"]');
CREATE TABLE ask_conversations (
  conversation_id TEXT PRIMARY KEY,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  updated_at TEXT NOT NULL
);
CREATE TABLE ask_messages (
  conversation_id TEXT NOT NULL,
  seq INTEGER NOT NULL,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  PRIMARY KEY (conversation_id, seq)
);
CREATE TABLE ask_actions (
  action_id TEXT PRIMARY KEY,
  conversation_id TEXT NOT NULL,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  status TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE TRIGGER definition_version_identities_no_update BEFORE UPDATE ON definition_version_identities
BEGIN SELECT RAISE(ABORT, 'definition version identities are immutable'); END;
CREATE TRIGGER definition_version_identities_no_delete BEFORE DELETE ON definition_version_identities
BEGIN SELECT RAISE(ABORT, 'definition version identities are immutable'); END;
CREATE TRIGGER definition_retention_guard_single
BEFORE INSERT ON definition_retention_guard WHEN EXISTS(SELECT 1 FROM definition_retention_guard)
BEGIN SELECT RAISE(ABORT, 'definition retention guard already active'); END;
CREATE TRIGGER definition_audit_no_update BEFORE UPDATE ON definition_change_audit BEGIN SELECT RAISE(ABORT, 'definition_change_audit is append-only'); END;
CREATE TRIGGER definition_audit_no_replace BEFORE INSERT ON definition_change_audit
WHEN EXISTS(SELECT 1 FROM definition_change_audit WHERE audit_id=NEW.audit_id OR created_order=NEW.created_order)
BEGIN SELECT RAISE(ABORT, 'definition audit rows cannot be replaced'); END;
CREATE TRIGGER definition_audit_guarded_delete
BEFORE DELETE ON definition_change_audit WHEN NOT EXISTS(SELECT 1 FROM definition_retention_guard)
BEGIN SELECT RAISE(ABORT, 'definition audit delete requires retention guard'); END;
CREATE TRIGGER definition_heads_no_delete BEFORE DELETE ON definition_heads BEGIN SELECT RAISE(ABORT, 'definition heads cannot be deleted'); END;
CREATE TRIGGER definition_history_heads_no_delete BEFORE DELETE ON definition_history_heads BEGIN SELECT RAISE(ABORT, 'definition history heads cannot be deleted'); END;
CREATE TRIGGER definition_identities_no_replace BEFORE INSERT ON definition_version_identities
WHEN EXISTS(SELECT 1 FROM definition_version_identities WHERE version_id=NEW.version_id OR
  (workflow_name=NEW.workflow_name AND history_version=NEW.history_version))
BEGIN SELECT RAISE(ABORT, 'definition identities cannot be replaced'); END;
CREATE TRIGGER definition_versions_no_replace BEFORE INSERT ON definition_versions
WHEN EXISTS(SELECT 1 FROM definition_versions WHERE version_id=NEW.version_id OR
  (workflow_name=NEW.workflow_name AND history_version=NEW.history_version))
BEGIN SELECT RAISE(ABORT, 'definition versions cannot be replaced'); END;
CREATE TRIGGER definition_versions_no_update BEFORE UPDATE ON definition_versions
BEGIN SELECT RAISE(ABORT, 'definition_versions is append-only'); END;
CREATE TRIGGER definition_versions_guarded_delete
BEFORE DELETE ON definition_versions WHEN NOT EXISTS(SELECT 1 FROM definition_retention_guard)
BEGIN SELECT RAISE(ABORT, 'definition version delete requires retention guard'); END;
CREATE TRIGGER definition_history_guarded_delete
BEFORE DELETE ON definition_history_versions WHEN NOT EXISTS(SELECT 1 FROM definition_retention_guard)
BEGIN SELECT RAISE(ABORT, 'definition history delete requires retention guard'); END;
CREATE TRIGGER definition_history_no_replace BEFORE INSERT ON definition_history_versions
WHEN EXISTS(SELECT 1 FROM definition_history_versions WHERE key=NEW.key AND version=NEW.version)
BEGIN SELECT RAISE(ABORT, 'definition history versions cannot be replaced'); END;
CREATE TRIGGER runtime_startup_identities_insert AFTER INSERT ON workflow_runtime_snapshots BEGIN DELETE FROM runtime_startup_identities WHERE session_id IN (NEW.workflow_execution_id); END;
CREATE TRIGGER runtime_startup_identities_update AFTER UPDATE OF workflow_execution_id, session_json ON workflow_runtime_snapshots BEGIN DELETE FROM runtime_startup_identities WHERE session_id IN (OLD.workflow_execution_id, NEW.workflow_execution_id); END;
CREATE TRIGGER runtime_startup_identities_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM runtime_startup_identities WHERE session_id IN (OLD.workflow_execution_id); END;
CREATE TRIGGER cli_startup_identities_insert AFTER INSERT ON cli_workflow_sessions BEGIN DELETE FROM cli_startup_identities WHERE session_id IN (NEW.session_id); END;
CREATE TRIGGER cli_startup_identities_update AFTER UPDATE OF session_id, record_json ON cli_workflow_sessions BEGIN DELETE FROM cli_startup_identities WHERE session_id IN (OLD.session_id, NEW.session_id); END;
CREATE TRIGGER cli_startup_identities_delete AFTER DELETE ON cli_workflow_sessions BEGIN DELETE FROM cli_startup_identities WHERE session_id IN (OLD.session_id); END;
CREATE INDEX definition_history_versions_order ON definition_history_versions(key, version);
CREATE INDEX definition_version_identities_workflow ON definition_version_identities(workflow_name, history_version);
CREATE INDEX definition_versions_workflow_created ON definition_versions(workflow_name, created_at);
CREATE INDEX definition_versions_document_digest ON definition_versions(document_digest);
CREATE INDEX definition_version_pins_workflow_history ON definition_version_pins(workflow_name, history_version);
CREATE INDEX definition_audit_workflow_order ON definition_change_audit(workflow_name, created_order);
CREATE INDEX idx_workflow_runtime_snapshots_updated ON workflow_runtime_snapshots (updated_at DESC, workflow_execution_id);
CREATE INDEX idx_workflow_runtime_snapshots_summary ON workflow_runtime_snapshots (workflow_id, session_status, updated_at DESC);
CREATE INDEX idx_workflow_runtime_snapshots_workflow_updated ON workflow_runtime_snapshots (workflow_id, updated_at DESC, workflow_execution_id);
CREATE INDEX idx_workflow_runtime_snapshots_parent ON workflow_runtime_snapshots (parent_session_id, created_at, workflow_execution_id);
CREATE INDEX idx_workflow_runtime_snapshots_root ON workflow_runtime_snapshots (root_session_id, created_at, workflow_execution_id);
CREATE INDEX idx_workflow_nested_invocations_child ON workflow_nested_invocations (json_extract(reservation_json, '$.childSnapshot.session.sessionId'));
CREATE INDEX workflow_runtime_payload_refs_root_digest ON workflow_runtime_payload_refs(root_session_id, digest);
CREATE INDEX workflow_runtime_executions_root_digest ON workflow_runtime_executions(root_session_id, payload_digest);
CREATE INDEX workflow_runtime_executions_execution ON workflow_runtime_executions(workflow_execution_id, execution_id);
CREATE INDEX workflow_nested_invocation_refs_root_digest ON workflow_nested_invocation_refs(root_session_id, digest);
CREATE INDEX idx_bot_session_links_bot ON bot_session_links (bot_id, linked_at);
CREATE INDEX idx_bot_suggestions_bot ON bot_suggestions (bot_id, status);
CREATE INDEX idx_bot_memory_changes_bot ON bot_memory_changes (bot_id, created_at);
CREATE INDEX idx_activity_requests_session ON activity_requests (session_id, status);
CREATE INDEX idx_workflow_messages_inbox ON workflow_messages (workflow_execution_id, to_step_id, lifecycle_status, created_order, communication_id);
CREATE INDEX idx_workflow_messages_outbox ON workflow_messages (workflow_execution_id, from_step_id, created_order, communication_id);
CREATE INDEX idx_workflow_messages_session_order ON workflow_messages (workflow_execution_id, created_order DESC, communication_id DESC);
CREATE INDEX idx_workflow_messages_source_exec ON workflow_messages (source_step_execution_id, created_order);
CREATE INDEX idx_workflow_message_payload_string ON workflow_message_payload_index (workflow_execution_id, key, string_value, communication_id);
CREATE INDEX idx_workflow_message_payload_number ON workflow_message_payload_index (workflow_execution_id, key, number_value, communication_id);
CREATE INDEX idx_workflow_message_payload_bool ON workflow_message_payload_index (workflow_execution_id, key, bool_value, communication_id);
CREATE INDEX idx_cli_workflow_sessions_updated ON cli_workflow_sessions (updated_at DESC, session_id);
CREATE INDEX idx_cli_workflow_sessions_workflow_status_updated ON cli_workflow_sessions (workflow_name, status, updated_at DESC);
CREATE INDEX idx_ask_actions_conversation ON ask_actions (conversation_id);
COMMIT;

PRAGMA user_version = 13;
