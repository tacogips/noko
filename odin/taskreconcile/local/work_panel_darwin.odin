#+build darwin
package reconcilestore

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import tc "../../taskcommand"

// A native selection names the database file and its private parent together.
// The write path compares this pin against the writer's own open store.
Work_Store_Identity :: struct {
	device, directory, file: u64,
}

@(private)
work_identity :: proc(store: Located) -> Work_Store_Identity {
	return {store.device, store.directory_ino, store.file_ino}
}

@(private)
work_store_matches :: proc(expected: Work_Store_Identity, store: Located) -> bool {
	return expected == {} || expected == work_identity(store)
}

work_store_identity :: proc(database: string, allocator: mem.Allocator) -> (Work_Store_Identity, bool) {
	store, status := locate(database, allocator)
	if status != .Found {return {}, false}
	if posix.close(posix.FD(store.directory)) != .OK {return {}, false}
	return work_identity(store), true
}

Work_Panel_Action :: enum u8 {
	None,
	Start,
	Recover_Report,
	Waiting,
	Successor,
}

Work_Panel_Row :: struct {
	task, source, handover, question, question_text: string,
	version, fence: i64,
	action: Work_Panel_Action,
}

WORK_PANEL_PAGE :: 32
WORK_PANEL_ID_BYTES :: 256

// The native panel lists actual legacy task identities. It requests one bounded
// page at a time and reuses the signed report and successor readers for details.
work_panel_rows :: proc(database, after: string, a: mem.Allocator) ->
	(rows: []Work_Panel_Row, identity: Work_Store_Identity, more, ok: bool) {
	store, status := locate(database, a)
	if status != .Found {return}
	db := Db{allocator = a}
	complete := false
	defer {
		db_close(&db)
		if !complete {_ = posix.close(posix.FD(store.directory))}
	}
	absent, failure := read_open(&db, database)
	if absent || failure != "" || !run(&db, "BEGIN") {return}
	ids, read := text_rows(&db, `SELECT id FROM work_tasks
		WHERE id>?1 AND length(CAST(id AS BLOB)) BETWEEN 1 AND 256
		ORDER BY id LIMIT 33`, {after})
	if !read {return}
	out, allocation := make([]Work_Panel_Row, min(len(ids), WORK_PANEL_PAGE), a)
	if allocation != nil {return}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return}
	defer virtual.arena_destroy(&scratch)
	db.allocator = virtual.arena_allocator(&scratch)
	for id, i in ids[:len(out)] {
		row := work_panel_row(&db, store, id)
		for field in ([]^string{&row.source, &row.handover, &row.question, &row.question_text}) {
			value, copied := strings.clone(field^, a)
			if copied != nil {return}
			field^ = value
		}
		out[i] = row
		virtual.arena_free_all(&scratch)
	}
	db.allocator = a
	valid := same_file(database, store, a) && work_panel_close(&db)
	complete = true
	if posix.close(posix.FD(store.directory)) != .OK || !valid {return}
	return out, work_identity(store), len(ids) > len(out), true
}

@(private)
work_panel_row :: proc(db: ^Db, store: Located, task: string) -> Work_Panel_Row {
	out := Work_Panel_Row{task = task}
	bounded, count := one_integer(db, "SELECT length(CAST(payload_json AS BLOB))<=?2 FROM work_tasks WHERE id=?1", {task, LOCAL_REPORT_LIMIT})
	if !count || bounded != 1 {return out}
	row, found, read := task_row(db, task)
	if !read || !found || !row.consistent {return out}
	out.version, out.fence = row.version, row.fence
	prior, attempted, checked := latest_attempt(db, task)
	if !checked {return out}
	if !attempted && row.state == "ready" {
		draft, parsed := tc.json_parse(row.payload, db.allocator)
		plan, _ := tc.json_get(draft, "plan")
		workflow, _ := tc.json_get(plan, "workflow")
		name, _ := tc.json_string(workflow, "name")
		_, leasable := tc.lease_policy(draft)
		_, scoped := tc.scope_of(workflow)
		facts, failure := run_admission_facts(db, task, row, prior, false, row.version,
			parsed && name != "" && leasable && scoped)
		if failure == "" && facts.refusal == .None {out.action = .Start}
		return out
	}
	if !attempted || prior.session == "" || len(prior.session) > WORK_PANEL_ID_BYTES {return out}
	switch row.state {
	case "running":
		inputs, loaded := report_inputs(db, store, prior.session)
		if !loaded || inputs.task != task || inputs.phase != "pending_report" {return out}
		if _, verified := verify_run_report(db, inputs); !verified {return out}
		out.source, out.action = prior.session, .Recover_Report
	case "waiting", "scheduled":
		packet, failure := latest_packet(db, store, task)
		if failure != "" || packet.session != prior.session || len(packet.id) > WORK_PANEL_ID_BYTES {return out}
		contract, _ := tc.json_get(packet.root, "contract")
		continuation, _ := tc.json_get(contract, "continuation")
		schema, _ := tc.json_get(continuation, "schema")
		if schema.kind != .Number || schema.text != tc.LOCAL_CONTINUATION_SCHEMA {return out}
		if row.state == "waiting" && packet.status == "sealed" {
			reason, _ := tc.json_get(packet.root, "reason")
			question, _ := tc.json_get(reason, "question")
			id, _ := tc.json_string(question, "id")
			label, _ := tc.json_string(question, "text")
			if id == "" || len(id) > WORK_PANEL_ID_BYTES || len(label) > 4096 {return out}
			out.source, out.handover, out.question, out.question_text = prior.session, packet.id, id, label
			out.action = .Waiting
		} else if row.state == "scheduled" {
			if _, valid := read_successor_source(db, store, task, prior.session, packet.id); valid {
				out.source, out.handover, out.action = prior.session, packet.id, .Successor
			}
		}
	}
	return out
}

// Reopen a Start selection using the indexed work_tasks ID and counters, and
// only return the exact bounded row from the same private file.
work_panel_start :: proc(database: string, identity: Work_Store_Identity, selected: Work_Panel_Row,
                        a: mem.Allocator) -> (tc.Json, bool) {
	if identity == {} || selected.action != .Start {return {}, false}
	db := Db{allocator = a}
	defer db_close(&db)
	store, status := locate(database, a)
	if status != .Found {return {}, false}
	matching := identity == work_identity(store)
	if posix.close(posix.FD(store.directory)) != .OK || !matching {return {}, false}
	absent, failure := read_open(&db, database)
	if absent || failure != "" {return {}, false}
	payload, found := one_text(&db, `SELECT payload_json FROM work_tasks WHERE id=?1
		AND version=?2 AND fence=?3 AND state='ready' AND length(CAST(payload_json AS BLOB))<=?4
		AND json_extract(payload_json,'$.id') IS id AND json_extract(payload_json,'$.version') IS version
		AND json_extract(payload_json,'$.fence') IS fence AND json_extract(payload_json,'$.state') IS state`,
		{selected.task, selected.version, selected.fence, LOCAL_REPORT_LIMIT})
	if !found || !same_file(database, store, a) || !work_panel_close(&db) {return {}, false}
	return tc.json_parse(payload, a)
}

@(private)
work_panel_close :: proc(db: ^Db) -> bool {
	if db.handle == nil || sqlite3_close(db.handle) != 0 {return false}
	db.handle = nil
	return true
}
