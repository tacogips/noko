#+build darwin
package gcsweep_remove

// The tombstone tables and permanent write fences of the retention layout: the
// same columns, trigger names and messages, so a late writer of either
// implementation cannot bring a deleted session back.

import "core:strings"

@(private)
CREATE_TOMBSTONES :: "CREATE TABLE IF NOT EXISTS session_retention_tombstones (session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL, root_id TEXT NOT NULL, pruned_at TEXT NOT NULL, artifact_root TEXT NOT NULL, memory_root TEXT NOT NULL, payload_bytes INTEGER NOT NULL, cleanup_pending INTEGER NOT NULL)"

@(private)
CREATE_MESSAGE_TOMBSTONES :: "CREATE TABLE IF NOT EXISTS session_message_retention_tombstones (session_id TEXT PRIMARY KEY, pruned_at TEXT NOT NULL, workflow_id TEXT NOT NULL DEFAULT '', message_bytes INTEGER NOT NULL DEFAULT 0)"

@(private)
SESSION_MESSAGE :: "session payloads expired under terminal retention"
@(private)
MESSAGE_MESSAGE :: "workflow messages expired under retention"

@(private)
Fence :: struct {
	table:          Table,
	class:          string, // "session" or "message"
	predicate:      string,
}

// Constant names only. No name is read from the database.
@(private, rodata)
FENCES := [?]Fence {
	{.Snapshots, "session", "session_id = NEW.session_id OR session_id = NEW.root_session_id OR (NEW.parent_session_id IS NOT NULL AND session_id = NEW.parent_session_id)"},
	{.Messages, "session", "session_id = NEW.workflow_execution_id"},
	{.Messages, "message", "session_id = NEW.workflow_execution_id"},
	{.Message_Index, "session", "session_id = NEW.workflow_execution_id"},
	{.Message_Index, "message", "session_id = NEW.workflow_execution_id"},
	{.Executions, "session", "session_id = NEW.session_id OR session_id = NEW.root_session_id"},
	{.Payloads, "session", "session_id = NEW.root_session_id"},
	{.Payload_Refs, "session", "session_id = NEW.root_session_id"},
	{.Nested, "session", "session_id = NEW.parent_session_id OR session_id = NEW.child_session_id"},
}

// Create the tombstone tables and fences inside the open transaction. A rollback
// removes them again.
@(private)
ensure_fences :: proc(db: ^Db, schema: ^Schema) -> bool {
	if !run(db, CREATE_TOMBSTONES) || !run(db, CREATE_MESSAGE_TOMBSTONES) {return false}
	for fence in FENCES {
		if fence.table not_in schema.tables {continue}
		table := TABLE_RULES[fence.table].name
		tombstones := "session_retention_tombstones"
		message := SESSION_MESSAGE
		if fence.class == "message" {
			tombstones, message = "session_message_retention_tombstones", MESSAGE_MESSAGE
		}
		for operation in ([2]string{"insert", "update"}) {
			verb := "INSERT" if operation == "insert" else "UPDATE"
			name, name_err := strings.concatenate({"noko_retention_", fence.class, "_", table, "_", operation}, db.allocator)
			if name_err != nil {return false}
			drop, drop_err := strings.concatenate({"DROP TRIGGER IF EXISTS ", name}, db.allocator)
			create, create_err := strings.concatenate({"CREATE TRIGGER ", name, " BEFORE ", verb, " ON ", table, " WHEN EXISTS (SELECT 1 FROM ", tombstones, " WHERE ", fence.predicate, ") BEGIN SELECT RAISE(ABORT, '", message, "'); END"}, db.allocator)
			if drop_err != nil || create_err != nil {return false}
			drop_c, drop_c_err := strings.clone_to_cstring(drop, db.allocator)
			create_c, create_c_err := strings.clone_to_cstring(create, db.allocator)
			if drop_c_err != nil || create_c_err != nil {return false}
			if !run(db, drop_c) || !run(db, create_c) {return false}
		}
	}
	return true
}
