#+build darwin
package memoryrecordstore

// Version commands. They run inside the validated transaction of serve.

import mr ".."
import "core:mem"
import "core:mem/virtual"
import "core:strings"

@(private)
links_within :: proc(db: rawptr, related: []i64, workflow: string, a: mem.Allocator) -> Error {
	for id in related {
		stmt := query(db, "SELECT workflow FROM records WHERE id=?1", id) or_return
		defer finish(stmt)
		done := next_row(stmt) or_return
		target: string
		if !done {
			target = col_text(stmt, 0, a) or_return
		}
		if !mr.link_resolves(!done, target, workflow) {
			return .Corrupt
		}
	}
	return .None
}

// The visible record, its head and every retained edge must agree.
@(private)
load_subject :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (r: mr.Record, head: mr.Head, err: Error) {
	record, found := load_record(db, cmd.memory_id, cmd.record_id, a) or_return
	if !found {
		return {}, {}, .Not_Found
	}
	// Retirement reports a selector mismatch after its head check.
	if cmd.verb != .Retire_History && cmd.workflow != "" &&
	   !mr.owns(record.workflow, record.node, record.has_node, cmd.workflow, cmd.node, cmd.has_node) {
		return {}, {}, .Owner
	}
	head = load_head(db, record, a) or_return
	if !mr.valid_head(head) {
		return {}, {}, .Corrupt
	}
	_ = encode_columns(record, a) or_return
	links_within(db, record.related, record.workflow, a) or_return
	stmt := query(db, "SELECT count(*) FROM versions v WHERE v.record_id=?1 AND (v.version<1 OR (v.parent IS NOT NULL AND (v.parent<1 OR v.parent>=v.version OR NOT EXISTS(SELECT 1 FROM versions p WHERE p.record_id=v.record_id AND p.version=v.parent))))", record.id) or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return {}, {}, .Corrupt
	}
	broken := col_int(stmt, 0) or_return
	if broken != 0 {
		return {}, {}, .Corrupt
	}
	return record, head, .None
}

// One retained snapshot bound to the visible subject. parent is zero when null.
@(private)
fetch_version :: proc(db: rawptr, visible: mr.Record, version: i64, a: mem.Allocator) -> (r: mr.Record, parent: i64, found: bool, err: Error) {
	stmt := query(db, "SELECT parent, length(CAST(record AS BLOB)), record FROM versions WHERE record_id=?1 AND version=?2", visible.id, version) or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return {}, 0, false, .None
	}
	if !col_is_null(stmt, 0) {
		parent = col_int(stmt, 0) or_return
	}
	size := col_int(stmt, 1) or_return
	if size < 1 || size > mr.MAX_SNAPSHOT_BYTES {
		return {}, 0, false, .Corrupt
	}
	text := col_text(stmt, 2, a) or_return
	snapshot, derr := mr.decode_snapshot(text, a)
	switch derr {
	case .Resource:
		return {}, 0, false, .Resource
	case .Invalid:
		return {}, 0, false, .Corrupt
	case .None:
	}
	if !mr.same_subject(visible, snapshot) {
		return {}, 0, false, .Corrupt
	}
	_ = encode_columns(snapshot, a) or_return
	links_within(db, snapshot.related, visible.workflow, a) or_return
	return snapshot, parent, true, .None
}

@(private)
version_line :: proc(r: mr.Record, version, revision: i64, a: mem.Allocator) -> (line: string, err: Error) {
	b := builder(a, mr.MAX_SNAPSHOT_BYTES + 128) or_return
	strings.write_string(&b, `{"version":`)
	strings.write_i64(&b, version)
	strings.write_string(&b, `,"revision":`)
	strings.write_i64(&b, revision)
	strings.write_string(&b, `,"record":`)
	mr.write_record(&b, r)
	strings.write_string(&b, "}\n")
	return built(&b)
}

@(private)
history_page :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	visible, head := load_subject(db, cmd, a) or_return
	b := builder(a, mr.MAX_OUTPUT_BYTES) or_return
	strings.write_string(&b, `{"versions":[`)
	// Decoded snapshots are released after each row.
	row: virtual.Arena
	if virtual.arena_init_growing(&row) != nil {
		return "", .Resource
	}
	defer virtual.arena_destroy(&row)
	stmt := query(db, "SELECT version, length(CAST(record AS BLOB)) FROM versions WHERE record_id=?1 AND (?2=0 OR version<?2) ORDER BY version DESC LIMIT ?3",
		visible.id, cmd.before_version, i64(cmd.limit)) or_return
	defer finish(stmt)
	total: i64
	count := 0
	for {
		done := next_row(stmt) or_return
		if done {
			break
		}
		version := col_int(stmt, 0) or_return
		size := col_int(stmt, 1) or_return
		if !mr.history_admits(version, cmd.before_version) {
			return "", .Corrupt
		}
		if size < 0 || size > mr.MAX_OUTPUT_BYTES - total {
			return "", .Limit
		}
		total += size
		virtual.arena_free_all(&row)
		snapshot, _, found := fetch_version(db, visible, version, virtual.arena_allocator(&row)) or_return
		if !found {
			return "", .Corrupt
		}
		if count > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"record":`)
		mr.write_sorted_record(&b, snapshot)
		strings.write_string(&b, `,"revision":`)
		strings.write_i64(&b, head.revision)
		strings.write_string(&b, `,"version":`)
		strings.write_i64(&b, version)
		strings.write_byte(&b, '}')
		count += 1
	}
	strings.write_string(&b, "]}\n")
	return built(&b)
}

@(private)
show_version :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	visible, head := load_subject(db, cmd, a) or_return
	snapshot, _, found := fetch_version(db, visible, cmd.version, a) or_return
	if !found {
		return "", .Not_Found
	}
	return version_line(snapshot, cmd.version, head.revision, a)
}

@(private)
move_error :: proc(status: mr.Move_Status) -> Error {
	switch status {
	case .Accept:
		return .None
	case .Conflict:
		return .Conflict
	case .Missing:
		return .Not_Found
	case .Exhausted:
		return .Exhausted
	case .Corrupt:
		return .Corrupt
	}
	return .Corrupt
}

@(private)
greatest_child :: proc(db: rawptr, id, current: i64) -> (best: i64, err: Error) {
	stmt := query(db, "SELECT version, coalesce(parent,0) FROM versions WHERE record_id=?1", id) or_return
	defer finish(stmt)
	for {
		done := next_row(stmt) or_return
		if done {
			return best, .None
		}
		version := col_int(stmt, 0) or_return
		parent := col_int(stmt, 1) or_return
		best = mr.redo_pick(best, version, parent, current)
	}
}

// Restore, undo and redo.
@(private)
move_version :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	visible, head := load_subject(db, cmd, a) or_return
	// A stale caller learns nothing about targets.
	move_error(mr.fence(head, cmd.expected_head)) or_return
	_, parent, found := fetch_version(db, visible, head.current, a) or_return
	if !found {
		return "", .Corrupt
	}
	move: mr.Move
	target: i64
	#partial switch cmd.verb {
	case .Undo:
		move = mr.decide_undo(head, cmd.expected_head, parent)
		target = move.head.current
	case .Redo:
		child := greatest_child(db, visible.id, head.current) or_return
		move = mr.decide_redo(head, cmd.expected_head, child)
		target = move.head.current
	case .Restore_Version:
		move = mr.decide_restore(head, cmd.expected_head)
		target = cmd.version
	case:
		return "", .Invalid
	}
	move_error(move.status) or_return
	snapshot, _, present := fetch_version(db, visible, target, a) or_return
	if !present {
		return "", .Not_Found if cmd.verb == .Restore_Version else .Corrupt
	}
	r := mr.apply_snapshot(visible, snapshot)
	columns := encode_columns(r, a) or_return
	write_one(db, "UPDATE records SET payload=?1, tags=?2, related=?3, files=?4 WHERE id=?5",
		r.payload, columns.tags, columns.related, columns.files, r.id) or_return
	if FAULT == "projection" {
		return "", .Io
	}
	if cmd.verb == .Restore_Version {
		text := snapshot_text(r, a) or_return
		write_one(db, "INSERT INTO versions(record_id, version, parent, record) VALUES(?1,?2,?3,?4)", r.id, move.head.current, move.parent, text) or_return
	}
	write_one(db, "UPDATE heads SET current=?1, last=?2, revision=?3 WHERE record_id=?4 AND current=?5 AND last=?6 AND revision=?7",
		move.head.current, move.head.last, move.head.revision, r.id, head.current, head.last, head.revision) or_return
	// The stored result must satisfy the same checks as any later read.
	after, moved := load_subject(db, cmd, a) or_return
	if moved != move.head {
		return "", .Corrupt
	}
	return version_line(after, move.head.current, move.head.revision, a)
}

@(private)
retire_history :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	visible, head := load_subject(db, cmd, a) or_return
	move_error(mr.fence(head, cmd.expected_head)) or_return
	if !mr.scope_matches(visible, cmd.workflow, cmd.node, cmd.tags) {
		return "", .Scope
	}
	count: i64
	{
		stmt := query(db, "SELECT version FROM versions WHERE record_id=?1", visible.id) or_return
		defer finish(stmt)
		for {
			done := next_row(stmt) or_return
			if done {
				break
			}
			version := col_int(stmt, 0) or_return
			if mr.retires(version, head.current, cmd.through_version) {
				count += 1
			}
		}
	}
	if count > 0 && mr.retirement_writes(cmd.dry_run) {
		// Surviving rows lose only their edge into the retired set.
		_ = run(db, "UPDATE versions SET parent=NULL WHERE record_id=?1 AND parent<=?2 AND parent<>?3 AND NOT (version<=?2 AND version<>?3)",
			visible.id, cmd.through_version, head.current) or_return
		if FAULT == "edges" {
			return "", .Io
		}
		removed := run(db, "DELETE FROM versions WHERE record_id=?1 AND version<=?2 AND version<>?3",
			visible.id, cmd.through_version, head.current) or_return
		if i64(removed) != count {
			return "", .Corrupt
		}
		_, kept := load_subject(db, cmd, a) or_return
		if kept != head {
			return "", .Corrupt
		}
	}
	b := builder(a, 64) or_return
	strings.write_string(&b, `{"retired":`)
	strings.write_i64(&b, count)
	strings.write_string(&b, "}\n")
	return built(&b)
}
