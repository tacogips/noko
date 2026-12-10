CREATE TABLE autonomous_tasks (
 item_id TEXT PRIMARY KEY REFERENCES work_items(id), topic TEXT NOT NULL REFERENCES topics(topic_id),
 repo_id TEXT NOT NULL, category TEXT NOT NULL, priority INTEGER NOT NULL,
 deps TEXT NOT NULL, zones TEXT NOT NULL, approved INTEGER NOT NULL,
 origin TEXT NOT NULL, epoch INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0,
 max_attempts INTEGER NOT NULL, merge_failures INTEGER NOT NULL DEFAULT 0,
 max_merge_failures INTEGER NOT NULL, rebase_retries INTEGER NOT NULL DEFAULT 0,
 drone TEXT, leased_until INTEGER, dispatch_state TEXT, author TEXT, head_sha TEXT, reviewed_sha TEXT,
 fingerprint TEXT
);
CREATE UNIQUE INDEX autonomous_fingerprint ON autonomous_tasks(topic, fingerprint) WHERE fingerprint IS NOT NULL;
PRAGMA user_version = 6;
