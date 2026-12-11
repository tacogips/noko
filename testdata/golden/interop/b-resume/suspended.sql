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
INSERT INTO workflow_runtime_snapshots VALUES('task-handover-answer-session-1',X'dc0500c70c696e7374616e63654b696e647764656661756c74c710646566696e6974696f6e536f75726365dc010ca7736f7572636550617468c8755c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f77735c2f7461736b2d68616e646f7665722d616e73776572476b696e644766696c6567646967657374c74039303062363461326638323334643438663561656262323532303538633264656538653435666539396431333534663735363263346330336330333235303533b7736f7572636553636f706567646972656374c70c776f726b666c6f774e616d65c7147461736b2d68616e646f7665722d616e73776572c715696e7374616e6365436f6e66696775726174696f6e0cc710696e7374616e63654964656e746974797764656661756c74c70d63757272656e74537465704964576170706c79c7145f7269656c6143616e6f6e6963616c5772697465c72438333732463433322d334441392d343241322d424339332d43463438393244344332454697637265617465644174c718323032362d31322d30345432333a34393a30382e3130345ac7175f7269656c614e6577457865637574696f6e436f756e741331c7165f7269656c61457865637574696f6e53746f7261676547726f77739773657373696f6e4964c71e7461736b2d68616e646f7665722d616e737765722d73657373696f6e2d31677374617475739773757370656e646564b7656e74727953746570496447706c616ea7776f726b666c6f774964c7147461736b2d68616e646f7665722d616e73776572c713656666656374697665537465704275646765741334c70e72657669657746696e64696e67730b7773757370656e64dc01f78770726f6475636572cc3c476b696e64c70d73746570457865637574696f6ec70f73746570457865637574696f6e4964c715706c616e2d617474656d70742d312d657865632d3167737465704964576170706c79877175657374696f6ecce74774657874c71d43686f6f736520746865206465706c6f796d656e74207461726765742ec70c616e73776572536368656d61cc59a770726f70657274696573cc2f676f7074696f6ecc2647656e756dcb137773746167696e67a770726f64756374696f6e477479706567737472696e674774797065676f626a6563748772657175697265647b676f7074696f6e276964c70f712d6465706c6f792d746172676574776f7074696f6e73cb3ccc192769647773746167696e67576c6162656c7753746167696e67cc1f276964a770726f64756374696f6e576c6162656ca750726f64756374696f6ec70c70726f67726573734e6f7465c735546865206465706c6f796d656e7420706c616e2069732072656164793b2077616974696e6720666f7220746865207461726765742ea7726561736f6e4b696e64c71175736572496e7075745265717569726564c70f73746570457865637574696f6e4964c715706c616e2d617474656d70742d312d657865632d31b773757370656e6465644174c718323032362d31322d30345432333a34393a30382e3138345a97757064617465644174c718323032362d31322d30345432333a34393a30382e3138345ac70d726f6f7453657373696f6e4964c71e7461736b2d68616e646f7665722d616e737765722d73657373696f6e2d31',NULL,X'0b',NULL,NULL,'2026-12-04T23:49:08.104Z','2026-12-04T23:49:08.184Z');
CREATE TABLE workflow_startup_identity_schema (name TEXT PRIMARY KEY, version INTEGER NOT NULL);
INSERT INTO workflow_startup_identity_schema VALUES('runtime_startup_identities',1);
INSERT INTO workflow_startup_identity_schema VALUES('cli_startup_identities',1);
CREATE TABLE runtime_startup_identities (
  session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL,
  execution_ids_json TEXT NOT NULL
    CHECK(json_valid(execution_ids_json) AND json_type(execution_ids_json)='array'));
INSERT INTO runtime_startup_identities VALUES('task-handover-answer-session-1','task-handover-answer','["plan-attempt-1-exec-1"]');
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
INSERT INTO workflow_runtime_payloads VALUES(1,'task-handover-answer-session-1','27963a384afeb39e750d8e9b87166dfc7904545e4e7744bc632b226ad16d5ccd',X'dc0a70c7155f7269656c61486973746f7279436f6e7472616374dc0144b7696e707574446967657374c74065343333303463646333386661643630306566306535346633333739323364613061626331613164383237633137326339376136306137303862663434386236c70d7061796c6f6164446967657374c74062313136366436646535653365326465303330376531336461343265653064616236623261333364646561363464393135313761633039356333363132376133c70f7661726961626c6573446967657374c74034343133366661333535623336373861313134366164313666376538363439653934666234666332316665373765383331306330363066363163616166663861c70e776f726b666c6f77446967657374c7406138623136613437323664316631633135613563336635346433636132333336306464303736383931336531336130363331646236313834393662343931626397617267756d656e74730cc70f667265736850726f6d707454657874c7f950726570617265206120636f6e63697365206465706c6f796d656e7420706c616e2e2041736b207468652075736572207768657468657220746f206465706c6f7920746f2073746167696e67206f722070726f64756374696f6e2e2052657475726e2074686520706c616e20617320627573696e657373204a534f4e20616e64207265717565737420612068616e646f7665722077697468207175657374696f6e2069642060712d6465706c6f792d746172676574602c20616e7377657220736368656d6120726571756972696e6720737472696e6720606f7074696f6e602c20616e6420726573756d65207374657020606170706c79602ec70f6d65726765645661726961626c6573dc01dbb75f7269656c61496e707574cc6ec710636f6d6d756e69636174696f6e4964730b876d657373616765730bc70d736f75726365537465704964730b6773746570496447706c616ec713776f726b666c6f77457865637574696f6e4964c71e7461736b2d68616e646f7665722d616e737765722d73657373696f6e2d31c711617661696c61626c654d656d6f72696573cc10476e6f64650b87776f726b666c6f770bc7116d656d6f7279436f6d6d616e6448656c7007676e6f6465496447706c616e876e6f64654b696e6467776f726b6572c71072756e74696d655661726961626c6573cc7cb75f7269656c61496e707574cc6ec710636f6d6d756e69636174696f6e4964730b876d657373616765730bc70d736f75726365537465704964730b6773746570496447706c616ec713776f726b666c6f77457865637574696f6e4964c71e7461736b2d68616e646f7665722d616e737765722d73657373696f6e2d31c713776f726b666c6f774465736372697074696f6ec74250617573652061207461736b20666f722061206465706c6f796d656e742074617267657420616e737765722c207468656e20726573756d65206174206170706c792ea7776f726b666c6f774964c7147461736b2d68616e646f7665722d616e73776572a770726f6d707454657874c7f950726570617265206120636f6e63697365206465706c6f796d656e7420706c616e2e2041736b207468652075736572207768657468657220746f206465706c6f7920746f2073746167696e67206f722070726f64756374696f6e2e2052657475726e2074686520706c616e20617320627573696e657373204a534f4e20616e64207265717565737420612068616e646f7665722077697468207175657374696f6e2069642060712d6465706c6f792d746172676574602c20616e7377657220736368656d6120726571756972696e6720737472696e6720606f7074696f6e602c20616e6420726573756d65207374657020606170706c79602ec711726573756d656450726f6d707454657874c7f950726570617265206120636f6e63697365206465706c6f796d656e7420706c616e2e2041736b207468652075736572207768657468657220746f206465706c6f7920746f2073746167696e67206f722070726f64756374696f6e2e2052657475726e2074686520706c616e20617320627573696e657373204a534f4e20616e64207265717565737420612068616e646f7665722077697468207175657374696f6e2069642060712d6465706c6f792d746172676574602c20616e7377657220736368656d6120726571756972696e6720737472696e6720606f7074696f6e602c20616e6420726573756d65207374657020606170706c79602ec71073797374656d50726f6d707454657874d803e352657475726e20636f6e6369736520627573696e657373204a534f4e2e5c6e5c6e52756e74696d65207661726961626c65732061726520617661696c61626c6520756e646572206072756e74696d655661726961626c6573602e205573652074686973204a534f4e2061732074686520617574686f72697461746976652072756e74696d655661726961626c6573206f626a6563743a5c6e60247269656c61456c696465644b65797360206c69737473206d657373616765207061796c6f6164206b6579732077686f73652076616c75657320657175616c2074686520746f702d6c6576656c2072756e74696d655661726961626c657320656e747279206f66207468652073616d65206e616d653b2060247269656c6153616d6541736020706f696e747320746f20616e206964656e746963616c207061796c6f616420656c7365776865726520696e2074686973206f626a6563742e5c6e7b5c225f7269656c61496e7075745c223a7b5c22636f6d6d756e69636174696f6e4964735c223a5b5d2c5c226d657373616765735c223a5b5d2c5c22736f75726365537465704964735c223a5b5d2c5c227374657049645c223a5c22706c616e5c222c5c22776f726b666c6f77457865637574696f6e49645c223a5c227461736b2d68616e646f7665722d616e737765722d73657373696f6e2d315c227d7d5c6e5c6e5265717569726564206f757470757420636f6e74726163743a20796f7572206f7574707574207061796c6f6164206d757374206265206f6e65204a534f4e206f626a6563742073617469736679696e672074686520666f6c6c6f77696e6720617574686f726564204a534f4e20536368656d612e5c6e52657475726e20746865206f626a656374206469726563746c792c20776974686f7574204d61726b646f776e2066656e636573206f72206578706c616e61746f72792070726f73652c20756e6c65737320746865207461736b20726571756972657320726f7574696e67206d657461646174612e5c6e5768656e20726f7574696e67206d657461646174612069732072657175697265642c20757365207b5c227768656e5c223a207b5c22636f6e646974696f6e5c223a20747275657d2c205c227061796c6f61645c223a207b2e2e2e7d7d3b2074686520736368656d61206170706c69657320746f207061796c6f61642c206e6f742074686520726f7574696e6720656e76656c6f70652e5c6e7b5c2270726f706572746965735c223a7b5c2273756d6d6172795c223a7b5c22747970655c223a5c22737472696e675c227d7d2c5c2272657175697265645c223a5b5c2273756d6d6172795c225d2c5c22747970655c223a5c226f626a6563745c227d',2756);
INSERT INTO workflow_runtime_payloads VALUES(3,'task-handover-answer-session-1','4ec4066b7c2f2e1b3ea7a9c5a24f351960454df7165a8a92b5497b4275024982',X'dc02cac7115f7269656c615061796c6f616452656673cb42c74032373936336133383461666562333965373530643865396238373136366466633739303435343565346537373434626336333262323236616431366435636364c70e61636365707465644f7574707574cc76a761636365707465644174c718323032362d31322d30345432333a34393a30382e3136375ac70c6973526f6f744f757470757402777061796c6f6164cc2a7773756d6d617279c720507265706172656420612073616665206465706c6f796d656e7420706c616e2e477768656e8c67616c7761797301c70d616461707465724f7574707574cc51c710636f6d706c6574696f6e50617373656401576d6f64656cc7107461736b2d7265706169722d6c6f6f708770726f7669646572c70d7363656e6172696f2d6d6f636b477768656e8c67616c776179730177617474656d70741331776261636b656e64b7636f6465782d6167656e74c7176261636b656e64576f726b696e674469726563746f7279c8575c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f776f726b737061636597637265617465644174c718323032362d31322d30345432333a34393a30382e3135345ab7657865637574696f6e4964c715706c616e2d617474656d70742d312d657865632d31c70d696e707574536e617073686f74cc54c710247269656c615061796c6f6164526566c74032373936336133383461666562333965373530643865396238373136366466633739303435343565346537373434626336333262323236616431366435636364676e6f6465496447706c616e6773746174757397636f6d706c657465646773746570496447706c616e97757064617465644174c718323032362d31322d30345432333a34393a30382e3137315a',794);
CREATE TABLE workflow_runtime_payload_refs (
  root_session_id TEXT NOT NULL,
  parent_digest TEXT NOT NULL,
  digest TEXT NOT NULL,
  PRIMARY KEY(root_session_id, parent_digest, digest)
) WITHOUT ROWID;
INSERT INTO workflow_runtime_payload_refs VALUES('task-handover-answer-session-1','4ec4066b7c2f2e1b3ea7a9c5a24f351960454df7165a8a92b5497b4275024982','27963a384afeb39e750d8e9b87166dfc7904545e4e7744bc632b226ad16d5ccd');
CREATE TABLE workflow_runtime_executions (
  workflow_execution_id TEXT NOT NULL REFERENCES workflow_runtime_snapshots(workflow_execution_id) ON DELETE CASCADE,
  ordinal INTEGER NOT NULL,
  execution_id TEXT NOT NULL,
  root_session_id TEXT NOT NULL,
  payload_digest TEXT NOT NULL,
  PRIMARY KEY(workflow_execution_id, ordinal)
) WITHOUT ROWID;
INSERT INTO workflow_runtime_executions VALUES('task-handover-answer-session-1',0,'plan-attempt-1-exec-1','task-handover-answer-session-1','4ec4066b7c2f2e1b3ea7a9c5a24f351960454df7165a8a92b5497b4275024982');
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
INSERT INTO activity_events VALUES('task-handover-answer-session-1',1,'plan-attempt-1-exec-1','2026-12-04T23:49:08.154Z','stepStarted',X'cc4a776261636b656e64b7636f6465782d6167656e74676e6f6465496447706c616ec70e7265717565737465644d6f64656cc70c6770742d352e342d6d696e696773746570496447706c616e');
INSERT INTO activity_events VALUES('task-handover-answer-session-1',2,'plan-attempt-1-exec-1','2026-12-04T23:49:08.166Z','stepFinished',X'cc1d6773746174757397636f6d706c657465646773746570496447706c616e');
INSERT INTO activity_events VALUES('task-handover-answer-session-1',3,'plan-attempt-1-exec-1','2026-12-04T23:49:08.166Z','settled',X'cc5667636c6f736564cc3cc7127065726d697373696f6e52657175657374731330b7706c616e456e74726965731330977375626167656e7473133097746f6f6c43616c6c73133067726561736f6e97636f6d706c65746564');
CREATE TABLE activity_state (
  session_id TEXT PRIMARY KEY,
  state_json BLOB NOT NULL,
  last_seq INTEGER NOT NULL,
  first_retained_seq INTEGER NOT NULL,
  source TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
INSERT INTO activity_state VALUES('task-handover-answer-session-1',X'cce0776261636b656e64b7636f6465782d6167656e7487636f6d6d616e64730bc70d636f6e6669674f7074696f6e730bb76c6173744576656e744174c5103831383132303934382e313636323138c71170656e64696e67526571756573744964730b57706c616e730bc70e7265717565737465644d6f64656cc70c6770742d352e342d6d696e6967736f757263657773657373696f6e977375626167656e74730b97746f6f6c43616c6c730bca115f6a6f75726e616c4d61784576656e74734332303030ca175f6a6f75726e616c4d61785061796c6f616442797465734338313932',3,1,'session','2026-12-04T23:49:08.166Z');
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
INSERT INTO workflow_messages VALUES('task-handover-answer-session-1','comm-000001','plan','apply','workflow','direct','plan-attempt-1-exec-1',NULL,X'cc2a7773756d6d617279c720507265706172656420612073616665206465706c6f796d656e7420706c616e2e',X'0b','delivered',1,'2026-12-04T23:49:08.167Z');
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
INSERT INTO workflow_message_payload_index VALUES('task-handover-answer-session-1','comm-000001','summary','string','Prepared a safe deployment plan.',NULL,NULL);
CREATE TABLE cli_workflow_sessions (
  session_id TEXT PRIMARY KEY,
  record_json BLOB NOT NULL CHECK (json_valid(record_json, 8)),
  updated_at TEXT NOT NULL,
  workflow_name TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.workflowName')) STORED,
  workflow_id TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.session.workflowId')) STORED,
  status TEXT NOT NULL GENERATED ALWAYS AS (json_extract(record_json, '$.session.status')) STORED
);
INSERT INTO cli_workflow_sessions VALUES('task-handover-answer-session-1',X'dc02abc71072756e74696d655661726961626c65730cc7106d6f636b5363656e6172696f50617468c8895c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f77735c2f7461736b2d68616e646f7665722d616e737765725c2f6d6f636b2d7363656e6172696f2e6a736f6ec70c776f726b666c6f774e616d65c7147461736b2d68616e646f7665722d616e73776572a77265736f6c7574696f6edc0129c710776f726b696e674469726563746f7279c8575c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f776f726b7370616365c712696e636c756465446561637469766174656402c715776f726b666c6f77446566696e6974696f6e446972c85f5c2f7661725c2f666f6c646572735c2f776e5c2f71335f7a6a6773313574395f33363773383632376664307730303030676e5c2f545c2f6e6f6b6f2d696e7465726f702e486b594e304231665c2f73657373696f6e2d776f726b666c6f7773c70c776f726b666c6f774e616d65c7147461736b2d68616e646f7665722d616e737765725773636f706567646972656374c70e73657373696f6e53746f726167659763616e6f6e6963616c7773657373696f6ecc7ca7776f726b666c6f774964c7147461736b2d68616e646f7665722d616e73776572677374617475739773757370656e64656497757064617465644174c714323032362d31322d30345432333a34393a30385a9773657373696f6e4964c71e7461736b2d68616e646f7665722d616e737765722d73657373696f6e2d31','2026-12-04T23:49:08.184Z');
CREATE TABLE cli_startup_identities (
  session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL,
  execution_ids_json TEXT NOT NULL
    CHECK(json_valid(execution_ids_json) AND json_type(execution_ids_json)='array'));
INSERT INTO cli_startup_identities VALUES('task-handover-answer-session-1','task-handover-answer','["plan-attempt-1-exec-1"]');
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
