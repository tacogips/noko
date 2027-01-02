#+build darwin
package gcsweep_remove

// One pass over the session store: resume, results, messages, reclamation. Each
// family is deleted in its own transaction while the store owner and every
// member lock are held, after its facts were read again inside it.

import gs ".."
import gsl "../local"
import sc "../../sessioncli"
import st "../../runstore"
import tr "../../taskreconcile"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sys/posix"

@(private)
DESCRIPTOR_LIMIT :: 10_240

// The pinned directory, the store owner and one connection. It stays at one
// address (`st.Owner` stores its own) and `writer_end` accepts every partly
// opened state.
@(private)
Writer :: struct {
	directory: i32, // -1 when not open
	owner:     st.Owner,
	token:     u64,
	held:      bool,
	db:        Db,
	file:      gsl.Stat, // the admitted database
	leaf:      string, // borrowed from the request
	fenced:    bool, // the fences are committed
}

@(private)
writer_end :: proc(w: ^Writer) {
	db_close(&w.db)
	if w.held {
		_ = st.close(&w.owner, w.token)
		w.held = false
	}
	gsl.close_fd(w.directory)
	w.directory = -1
}

@(private)
same_file :: proc(w: ^Writer) -> bool {
	s, code := gsl.stat_at(w.directory, w.leaf)
	return code == 0 && s.dev == w.file.dev && s.ino == w.file.ino
}

// State of one run. `allocator` owns everything that leaves in `gs.Store_Run`,
// `scratch` lives for the run and `family` is emptied after every family.
@(private)
Pass :: struct {
	r:                   Store_Request,
	w:                   ^Writer,
	schema:              Schema,
	out:                 ^gs.Store_Run,
	allocator, scratch:  mem.Allocator,
	family:              ^virtual.Arena,
	store_dir:           string,
	results_listed:      [dynamic]gs.Protected_Family,
	messages_listed:     [dynamic]gs.Protected_Family,
	skipped:             [dynamic]gs.Skipped_Artifact,
	// Preview only: the sessions an apply would retire before its message pass.
	retired:             [dynamic]gs.Session,
	// The run ends after what was committed: a fault hook, or a kept directory
	// whose reason could not be recorded.
	stopped:             bool,
}

@(private)
Cleanup :: enum u8 {
	Incomplete,
	Clean,
	Kept, // stays on purpose and does not count against the work limit
	Unreported, // stays, and its reason could not be recorded
}

@(private)
record_skipped :: proc(p: ^Pass, id, root, reason: string) -> bool {
	if !proceed(.Before_Skip, id) {return false}
	session, session_err := strings.clone(id, p.scratch)
	path, path_err := strings.concatenate({root, "/", id}, p.scratch)
	if session_err != nil || path_err != nil {return false}
	_, err := append(&p.skipped, gs.Skipped_Artifact{session, path, reason})
	return err == nil
}

// Remove the artifact directory of one retired session, or record why it stays.
@(private)
clean_artifact :: proc(p: ^Pass, id: string, allocator: mem.Allocator) -> Cleanup {
	root, device, state := open_artifact_root(p.r.artifact_root)
	if state == .Absent {return .Clean}
	if state != .Owned {
		return .Kept if record_skipped(p, id, p.r.artifact_root, UNREADABLE_OWNER) else .Unreported
	}
	defer gsl.close_fd(root)
	directory, kind, reason := classify(root, device, id, p.store_dir, p.r.default_layout, allocator)
	switch kind {
	case .Absent: return .Clean
	case .Leftover:
		if forget_record(root, id, p.store_dir) {return .Clean}
		return .Incomplete if record_skipped(p, id, p.r.artifact_root, INCOMPLETE) else .Unreported
	case .Kept, .Refused:
		return .Kept if record_skipped(p, id, p.r.artifact_root, reason) else .Unreported
	case .Owned, .Recorded:
	}
	defer gsl.close_fd(directory)
	removed := remove_recorded(root, directory, id, p.store_dir, p.r.stop) if kind == .Recorded else
	           remove_artifact(root, directory, device, id, p.store_dir, p.r.default_layout, allocator, p.r.stop)
	if !removed {
		return .Incomplete if record_skipped(p, id, p.r.artifact_root, INCOMPLETE) else .Unreported
	}
	return .Clean
}

@(private)
finish_tombstone :: proc(p: ^Pass, id: string) -> bool {
	return run(&p.w.db, "UPDATE session_retention_tombstones SET cleanup_pending=0, payload_bytes=0 WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2", {id, p.r.artifact_root})
}

// A walk over the pending cleanups of this artifact root in id order. It holds
// one page at a time, and no statement stays open between pages, so the rows may
// change while it walks. The next page starts after the last id of this one.
// Every pending id of the root is TEXT before the walk hands out the first one.
@(private)
Pending_Walk :: struct {
	page:  virtual.Arena, // owns `ids`
	ids:   []string,
	at:    int,
	after: [dynamic]u8, // the last id of the page before, owned by the run
	last:  bool,
}

@(private)
pending_begin :: proc(p: ^Pass, walk: ^Pending_Walk) -> bool {
	// The key may hold NULL or a BLOB. A range over ids skips the first and meets
	// the second only after earlier cleanups, so both are refused before any.
	foreign_ids := one_integer(&p.w.db, "SELECT EXISTS(SELECT 1 FROM session_retention_tombstones WHERE cleanup_pending=1 AND artifact_root=?1 AND typeof(session_id)<>'text')", {p.r.artifact_root}) or_return
	if foreign_ids != 0 {return false}
	walk.after.allocator = p.scratch
	return virtual.arena_init_growing(&walk.page) == nil
}

@(private)
pending_end :: proc(walk: ^Pending_Walk) {
	virtual.arena_destroy(&walk.page)
}

when FAULTS {
	@(private)
	pending_before_reset: proc(walk: ^Pending_Walk)
}

@(private)
pending_page :: proc(p: ^Pass, walk: ^Pending_Walk) -> bool {
	clear(&walk.after)
	if len(walk.ids) > 0 {
		last := walk.ids[len(walk.ids) - 1]
		if n, err := append(&walk.after, last); err != nil || n != len(last) {return false}
	}
	when FAULTS {
		if pending_before_reset != nil {pending_before_reset(walk)}
	}
	walk.ids, walk.at = nil, 0
	virtual.arena_free_all(&walk.page)
	alloc := virtual.arena_allocator(&walk.page)
	ids, ids_err := make([]string, PENDING_PAGE, alloc)
	if ids_err != nil {return false}
	db := &p.w.db
	stmt := prepare(db, "SELECT session_id FROM session_retention_tombstones WHERE cleanup_pending=1 AND artifact_root=?1 AND session_id>?2 ORDER BY session_id LIMIT ?3", {p.r.artifact_root, string(walk.after[:]), i64(PENDING_PAGE)}) or_return
	defer sqlite3_finalize(stmt)
	held := 0
	for held < len(ids) {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {break}
		if rc != STEP_ROW {
			note(db)
			return false
		}
		ids[held] = column_clone(stmt, 0, alloc) or_return
		held += 1
	}
	walk.ids = ids[:held]
	walk.last = held < PENDING_PAGE
	when FAULTS {
		pending_page_peak = max(pending_page_peak, held)
	}
	return true
}

// The next pending id, valid until the following call. `more` is false at the
// end of the queue.
@(private)
pending_next :: proc(p: ^Pass, walk: ^Pending_Walk) -> (id: string, more: bool, ok: bool) {
	if walk.at == len(walk.ids) {
		if walk.last {return "", false, true}
		pending_page(p, walk) or_return
		if len(walk.ids) == 0 {return "", false, true}
	}
	id = walk.ids[walk.at]
	walk.at += 1
	return id, true, true
}

// Finish cleanups an earlier run left pending. `attempted` reduces the budget of
// the results pass.
@(private)
resume_pending :: proc(p: ^Pass) -> (attempted: int, ok: bool) {
	if .Tombstones not_in p.schema.tables {return 0, true}
	walk: Pending_Walk
	pending_begin(p, &walk) or_return
	defer pending_end(&walk)
	alloc := virtual.arena_allocator(p.family)
	for attempted < gs.FAMILY_WORK_LIMIT {
		if stopping(p.r.stop) {return attempted, false}
		id, more := pending_next(p, &walk) or_return
		if !more {break}
		if !sc.session_id_ok(id) {continue}
		defer virtual.arena_free_all(p.family)
		locks, state := lock_family(p.w.directory, {id}, alloc)
		if state != .Held {
			attempted += 1
			continue
		}
		defer unlock_family(&locks)
		// A session that is stored is never cleaned, whatever a tombstone says.
		stored := one_integer(&p.w.db, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1", {id}) or_return
		if stored != 0 {continue}
		switch clean_artifact(p, id, alloc) {
		case .Clean:
			if stopping(p.r.stop) {return attempted, false}
			finish_tombstone(p, id) or_return
			attempted += 1
		case .Incomplete: attempted += 1
		case .Kept:
		case .Unreported: return attempted, false
		}
	}
	return attempted, true
}

// Whether clean_artifact would spend an attempt on id. Nothing is removed.
@(private)
artifact_would_go :: proc(p: ^Pass, id: string, allocator: mem.Allocator) -> bool {
	root, device, state := open_artifact_root(p.r.artifact_root)
	if state == .Absent {return true}
	if state != .Owned {return false}
	defer gsl.close_fd(root)
	directory, kind, _ := classify(root, device, id, p.store_dir, p.r.default_layout, allocator)
	switch kind {
	case .Absent, .Leftover: return true
	case .Kept, .Refused: return false
	case .Owned, .Recorded:
	}
	gsl.close_fd(directory)
	return true
}

// The attempts resume_pending would take from the results budget, for a preview.
// It takes no lock and changes nothing.
@(private)
pending_attempts :: proc(p: ^Pass) -> (attempted: int, ok: bool) {
	if .Tombstones not_in p.schema.tables {return 0, true}
	walk: Pending_Walk
	pending_begin(p, &walk) or_return
	defer pending_end(&walk)
	for attempted < gs.FAMILY_WORK_LIMIT {
		if stopping(p.r.stop) {return attempted, false}
		id, more := pending_next(p, &walk) or_return
		if !more {break}
		if !sc.session_id_ok(id) {continue}
		stored := one_integer(&p.w.db, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1", {id}) or_return
		if stored != 0 {continue}
		if artifact_would_go(p, id, virtual.arena_allocator(p.family)) {attempted += 1}
		virtual.arena_free_all(p.family)
	}
	return attempted, true
}

@(private)
Outcome :: enum u8 {
	Failed,
	Committed,
	Locked,
	Changed,
	Stopped, // a fault hook ended the run before the commit
}

// What one committed family removed.
@(private)
Removed :: struct {
	bytes, message_bytes, orphans: u64,
}

@(private)
Member_Delete :: struct {
	table: Table,
	sql:   cstring,
}

// The closed list of statements that remove the rows of one member.
@(private, rodata)
MEMBER_DELETES := [?]Member_Delete {
	{.Nested_Refs, "DELETE FROM workflow_nested_invocation_refs WHERE invocation_key IN (SELECT invocation_key FROM workflow_nested_invocations WHERE parent_session_id=?1 OR child_session_id=?1)"},
	{.Nested, "DELETE FROM workflow_nested_invocations WHERE parent_session_id=?1 OR child_session_id=?1"},
	{.Executions, "DELETE FROM workflow_runtime_executions WHERE session_id=?1"},
	{.Cancellations, "DELETE FROM work_cancellations WHERE session_id=?1"},
	{.Attempts, "DELETE FROM work_attempts WHERE session_id=?1"},
	{.Snapshots, "DELETE FROM workflow_runtime_snapshots WHERE session_id=?1"},
	{.Claims, "DELETE FROM workflow_session_claims WHERE session_id=?1"},
	{.Claim_Protocol, "DELETE FROM workflow_claim_protocol WHERE session_id=?1"},
	{.Attempt_Proofs, "DELETE FROM workflow_attempt_proofs WHERE session_id=?1"},
	{.Routes, "DELETE FROM workflow_execution_routes WHERE session_id=?1"},
	{.Admissions, "DELETE FROM workflow_execution_admissions WHERE session_id=?1"},
	{.Owners, "DELETE FROM workflow_execution_owners WHERE session_id=?1"},
	{.Review_Receipts, "DELETE FROM workflow_review_receipts WHERE session_id=?1"},
	{.Review_Stages, "DELETE FROM workflow_review_stages WHERE session_id=?1"},
}

@(private)
delete_messages_of :: proc(p: ^Pass, id: string) -> bool {
	db := &p.w.db
	if .Message_Index in p.schema.tables {
		run(db, "DELETE FROM workflow_message_payload_index WHERE workflow_execution_id=?1", {id}) or_return
	}
	if .Messages in p.schema.tables {
		run(db, "DELETE FROM workflow_messages WHERE workflow_execution_id=?1", {id}) or_return
	}
	return true
}

// Release the payloads of a root that has no session left, as `release_scope`
// of the Rust payload store does.
@(private)
release_payloads :: proc(p: ^Pass, root: string) -> bool {
	db := &p.w.db
	nested, refs := .Nested_Refs in p.schema.tables, .Payload_Refs in p.schema.tables
	sql: cstring = "DELETE FROM workflow_runtime_payloads AS p WHERE p.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256)"
	if nested && refs {
		sql = "DELETE FROM workflow_runtime_payloads AS p WHERE p.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_nested_invocation_refs n WHERE n.root_session_id=p.root_session_id AND n.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payload_refs r WHERE r.root_session_id=p.root_session_id AND r.child_sha256=p.sha256)"
	} else if nested {
		sql = "DELETE FROM workflow_runtime_payloads AS p WHERE p.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_nested_invocation_refs n WHERE n.root_session_id=p.root_session_id AND n.payload_sha256=p.sha256)"
	} else if refs {
		sql = "DELETE FROM workflow_runtime_payloads AS p WHERE p.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payload_refs r WHERE r.root_session_id=p.root_session_id AND r.child_sha256=p.sha256)"
	}
	for {
		deleted := run_counted(db, sql, {root}) or_return
		if deleted == 0 {return true}
		if refs {
			run(db, "DELETE FROM workflow_runtime_payload_refs AS r WHERE r.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payloads p WHERE p.root_session_id=r.root_session_id AND p.sha256=r.parent_sha256)", {root}) or_return
		}
	}
}

// Tombstones and rows of an admitted results family.
@(private)
delete_results_rows :: proc(p: ^Pass, fresh: []gs.Session, pruned_at: string) -> bool {
	db := &p.w.db
	for s in fresh {
		run(db, "INSERT INTO session_retention_tombstones(session_id,workflow_id,root_id,pruned_at,artifact_root,memory_root,payload_bytes,cleanup_pending) VALUES (?1,?2,?3,?4,?5,'',?6,1)", {s.id, s.workflow, s.root, pruned_at, p.r.artifact_root, i64(s.result_bytes)}, 1) or_return
	}
	for s in fresh {
		for d in MEMBER_DELETES {
			if d.table not_in p.schema.tables {continue}
			// The references are found through the invocations.
			if d.table == .Nested_Refs && .Nested not_in p.schema.tables {continue}
			run(db, d.sql, {s.id}, 1 if d.table == .Snapshots else -1) or_return
		}
		if !p.r.independent {delete_messages_of(p, s.id) or_return}
	}
	for s in fresh {
		left := one_integer(db, "SELECT count(*) FROM workflow_runtime_snapshots WHERE root_session_id=?1", {s.id}) or_return
		if left == 0 {release_payloads(p, s.id) or_return}
	}
	return true
}

// Tombstones and messages of an admitted message family.
@(private)
delete_message_rows :: proc(p: ^Pass, fresh: []gs.Session, pruned_at: string) -> bool {
	db := &p.w.db
	for s in fresh {
		run(db, "INSERT INTO session_message_retention_tombstones(session_id,workflow_id,pruned_at,message_bytes) VALUES (?1,?2,?3,?4) ON CONFLICT(session_id) DO NOTHING", {s.id, s.workflow, pruned_at, i64(s.message_bytes)}) or_return
		delete_messages_of(p, s.id) or_return
	}
	return true
}

when FAULTS {
	@(private)
	witness_begin_observer: proc(db: ^Db)
	@(private)
	witness_preview_observer: proc(db: ^Db, id: string)
}

// Delete one planned family. `planned` is in id order.
@(private)
delete_family :: proc(p: ^Pass, planned: []gs.Session, rules: gs.Family_Rules, remaining: u64) -> (removed: Removed, outcome: Outcome) {
	alloc := virtual.arena_allocator(p.family)
	defer virtual.arena_free_all(p.family)
	ids, ids_err := make([]string, len(planned), alloc)
	if ids_err != nil {return {}, .Failed}
	for s, i in planned {ids[i] = s.id}
	if !proceed(.Before_Locks, ids[0]) {return {}, .Stopped}
	locks, lock_state := lock_family(p.w.directory, ids, alloc)
	if lock_state != .Held {return {}, .Locked}
	defer unlock_family(&locks)
	if stopping(p.r.stop) || !proceed(.Before_Begin, ids[0]) {return {}, .Stopped}

	db := &p.w.db
	db.code = 0
	if !run(db, "BEGIN IMMEDIATE") {return {}, .Failed}
	when FAULTS {
		if witness_begin_observer != nil {witness_begin_observer(db)}
	}
	// A stopped run leaves the transaction to the close of the connection.
	open := true
	defer if open {_ = run(db, "ROLLBACK")}
	// The schema as it will be after this commit.
	schema := p.schema
	if !p.w.fenced {
		if !ensure_fences(db, &p.schema) {return {}, .Failed}
		p.schema.tables += {.Tombstones, .Message_Tombstones}
	}
	// Restored when this transaction does not commit.
	committed := false
	defer if !committed {p.schema = schema}

	fresh, fresh_state := read_family(db, p.schema, ids, alloc)
	if fresh_state != .Ok {return {}, .Changed if fresh_state == .Invalid else .Failed}
	links, link_state := read_links(db, p.schema, ids, alloc)
	if link_state != .Ok {return {}, .Changed if link_state == .Invalid else .Failed}
	verdict := gs.admit_family(
		{mode = p.r.mode, locked = true, planned = planned, fresh = fresh[:], links = links[:], rules = rules, remaining = remaining},
		alloc,
	)
	if verdict == .Execution_Locked {return {}, .Locked}
	if verdict != .Committed {return {}, .Changed}

	stamp: [tr.TIMESTAMP_BYTES]u8
	pruned_at := tr.format_rfc3339(p.r.now, .Auto, &stamp)
	deleted: bool
	if rules.kind == .Results {
		deleted = delete_results_rows(p, fresh[:], pruned_at)
	} else {
		deleted = delete_message_rows(p, fresh[:], pruned_at)
	}
	if !deleted {return {}, .Changed if veto(db) else .Failed}
	if st.owner_bound(&p.w.owner, p.w.token) != .None || !same_file(p.w) {return {}, .Failed}
	if !proceed(.Before_Commit, ids[0]) {
		open = false
		return {}, .Stopped
	}
	if stopping(p.r.stop) {return {}, .Stopped}
	// A deferred constraint fails here and the transaction stays open.
	if !run(db, "COMMIT") {return {}, .Changed if veto(db) else .Failed}
	open = false
	committed = true
	p.w.fenced = true

	for s in fresh {
		if rules.kind == .Results {
			removed.bytes += s.result_bytes
			if !p.r.independent {removed.message_bytes += s.message_bytes}
		} else {
			removed.bytes += s.message_bytes
			if s.orphan {removed.orphans += 1}
		}
	}
	if stopping(p.r.stop) || !proceed(.After_Commit, ids[0]) {
		p.stopped = true
		return removed, .Committed
	}
	if rules.kind == .Results {
		for id in ids {
			if stopping(p.r.stop) {
				p.stopped = true
				return removed, .Committed
			}
			// A directory that cannot go now stays pending.
			switch clean_artifact(p, id, alloc) {
			case .Clean:
				if stopping(p.r.stop) {
					p.stopped = true
					return removed, .Committed
				}
				if !finish_tombstone(p, id) {return removed, .Committed}
			case .Incomplete, .Kept:
			case .Unreported:
				p.stopped = true
				return removed, .Committed
			}
		}
	}
	return removed, .Committed
}

// The facts of one plan, read in one short transaction of a writer.
@(private)
read_facts :: proc(p: ^Pass, kind: gs.Byte_Kind) -> (sessions: [dynamic]gs.Session, links: [dynamic]gs.Link, state: Read_State) {
	db := &p.w.db
	writer := p.r.mode == .Apply
	if writer && !run(db, "BEGIN") {return sessions, links, .Failed}
	sessions, state = read_all(db, p.schema, p.scratch)
	if state == .Ok && kind == .Messages {state = read_orphans(db, p.schema, "", &sessions, p.scratch)}
	if state == .Ok {links, state = read_links(db, p.schema, nil, p.scratch)}
	if writer && !run(db, "ROLLBACK") && state == .Ok {state = .Failed}
	return
}

// Plan one category and, in `Apply`, delete each selected family. The result is
// the state of the store after this category.
@(private)
category :: proc(p: ^Pass, kind: gs.Byte_Kind, budget: int) -> gs.Store_State {
	sessions, links, state := read_facts(p, kind)
	// A preview plans the messages the results of an apply would leave behind.
	if state == .Ok && kind == .Messages && p.r.mode != .Apply {
		state = project_retired(&p.w.db, p.schema, p.retired[:], &sessions, &links, p.scratch)
	}
	if state != .Ok {return .Unsupported if state == .Invalid else .Failed}
	rules := gs.Family_Rules {
		limits = p.r.results if kind == .Results else p.r.messages,
		kind   = kind,
		kept   = p.r.kept,
		now_s  = p.r.now.seconds,
	}
	planned, ok := gs.family_plan(sessions[:], links[:], rules, gs.FAMILY_WORK_LIMIT, p.scratch)
	if !ok {return .Unsupported}
	result := &p.out.results if kind == .Results else &p.out.messages
	listed := &p.results_listed if kind == .Results else &p.messages_listed
	result.examined = true
	result.totals = planned.totals
	result.remaining = planned.totals.remaining if p.r.mode != .Apply else planned.totals.before
	for f in planned.families {
		if f.protection == .None {continue}
		result.protected_families += 1
		if _, err := append(listed, gs.Protected_Family{f.root, f.protection}); err != nil {return .Failed}
	}
	if p.r.mode != .Apply {
		// A preview lists what a live run would keep of the selected families.
		if kind == .Results {
			retiring := 0
			for f in planned.families {
				if !f.selected {continue}
				when FAULTS {
					if witness_preview_observer != nil {witness_preview_observer(&p.w.db, f.root)}
				}
				// An apply retires at most budget families, in this order.
				retires := retiring < budget
				retiring += 1
				for position in planned.order[f.first:f.first + f.count] {
					if !preview_artifact(p, sessions[position].id, p.r.artifact_root) {return .Failed}
					if retires && p.r.independent {
						if _, err := append(&p.retired, sessions[position]); err != nil {return .Failed}
					}
				}
			}
		}
		return .Done
	}
	attempts := 0
	for f in planned.families {
		if !f.selected {continue}
		if attempts >= budget {
			result.work_limit_reached = true
			break
		}
		attempts += 1
		members, err := make([]gs.Session, f.count, p.scratch)
		if err != nil {return .Failed}
		for position, i in planned.order[f.first:f.first + f.count] {members[i] = sessions[position]}
		removed, outcome := delete_family(p, members, rules, result.remaining)
		reason := gs.Reason.None
		switch outcome {
		case .Committed:
			result.removed_count += 1
			result.removed_bytes += removed.bytes
			result.remaining -= min(removed.bytes, result.remaining)
			result.orphans += removed.orphans
			p.out.followed_bytes += removed.message_bytes
		case .Locked:
			result.locked += 1
			reason = .Execution_Locked
		case .Changed:
			result.changed += 1
			reason = .Changed_During_Admission
		case .Failed: return .Failed
		case .Stopped:
			p.stopped = true
			return .Failed
		}
		if reason != .None {
			if _, listed_err := append(listed, gs.Protected_Family{f.root, reason}); listed_err != nil {return .Failed}
		}
		if p.stopped {return .Failed}
	}
	return .Done
}

// List a directory that a live run would keep, without changing it.
@(private)
preview_artifact :: proc(p: ^Pass, id, root_path: string) -> bool {
	root, device, state := open_artifact_root(root_path)
	if state != .Owned {return true}
	defer gsl.close_fd(root)
	alloc := virtual.arena_allocator(p.family)
	defer virtual.arena_free_all(p.family)
	owned := p.r.default_layout && root_path == p.r.artifact_root
	directory, kind, reason := classify(root, device, id, p.store_dir, owned, alloc)
	if kind == .Owned || kind == .Recorded {gsl.close_fd(directory)}
	if kind != .Kept {return true}
	return record_skipped(p, id, root_path, reason)
}

// The number of pending cleanups and the directories they keep.
@(private)
list_pending :: proc(p: ^Pass) -> (count: u64, ok: bool) {
	if .Tombstones not_in p.schema.tables {return 0, true}
	db := &p.w.db
	stmt := prepare(db, "SELECT session_id, artifact_root FROM session_retention_tombstones WHERE cleanup_pending=1 ORDER BY session_id") or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {return count, true}
		if rc != STEP_ROW {
			note(db)
			return count, false
		}
		count += 1
		id, id_ok := column_view(stmt, 0)
		root, root_ok := column_view(stmt, 1)
		if !id_ok || !root_ok {return count, false}
		if !preview_artifact(p, id, root) {return count, false}
	}
}

@(private)
root_less :: proc(a, b: gs.Protected_Family) -> bool {
	return a.root < b.root
}

// The first `MAX_LISTED` protected families by root, copied to the caller.
@(private)
publish_families :: proc(p: ^Pass, listed: []gs.Protected_Family) -> ([]gs.Protected_Family, bool) {
	slice.sort_by(listed, root_less)
	out, err := make([]gs.Protected_Family, min(len(listed), MAX_LISTED), p.allocator)
	if err != nil {return nil, false}
	for &f, i in out {
		root, root_err := strings.clone(listed[i].root, p.allocator)
		if root_err != nil {return nil, false}
		f = {root, listed[i].reason}
	}
	return out, true
}

@(private)
skipped_less :: proc(a, b: gs.Skipped_Artifact) -> bool {
	return a.path < b.path
}

// Kept directories by path, each once, copied to the caller.
@(private)
publish_skipped :: proc(p: ^Pass) -> ([]gs.Skipped_Artifact, bool) {
	// A stable sort keeps the first recorded reason of a path.
	slice.stable_sort_by(p.skipped[:], skipped_less)
	unique := 0
	for s in p.skipped {
		if unique > 0 && p.skipped[unique - 1].path == s.path {continue}
		p.skipped[unique] = s
		unique += 1
	}
	out, err := make([]gs.Skipped_Artifact, unique, p.allocator)
	if err != nil {return nil, false}
	for &item, i in out {
		s := p.skipped[i]
		session, session_err := strings.clone(s.session, p.allocator)
		path, path_err := strings.clone(s.path, p.allocator)
		if session_err != nil || path_err != nil {return nil, false}
		item = {session, path, s.reason}
	}
	return out, true
}

// A file URI that forbids every write and sidecar creation, owned by
// `allocator`. It is sized first and filled once, so it is whole or empty.
@(private)
immutable_uri :: proc(database: string, allocator: mem.Allocator) -> (string, bool) {
	hex := "0123456789ABCDEF"
	PREFIX :: "file:"
	SUFFIX :: "?immutable=1"
	escaped :: proc(c: u8) -> bool {return c == '%' || c == '?' || c == '#'}
	size := len(PREFIX) + len(SUFFIX)
	for i in 0 ..< len(database) {
		width := 3 if escaped(database[i]) else 1
		if size > max(int) - width {return "", false}
		size += width
	}
	out, err := make([]u8, size, allocator)
	if err != nil {return "", false}
	at := copy(out, PREFIX)
	for i in 0 ..< len(database) {
		c := database[i]
		if escaped(c) {
			out[at], out[at + 1], out[at + 2] = '%', hex[c >> 4], hex[c & 15]
			at += 3
		} else {
			out[at] = c
			at += 1
		}
	}
	copy(out[at:], SUFFIX)
	return string(out), true
}

@(private)
raise_descriptor_limit :: proc() {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK {return}
	want := min(limit.rlim_max, DESCRIPTOR_LIMIT)
	if limit.rlim_cur < want {
		limit.rlim_cur = want
		_ = posix.setrlimit(.NOFILE, &limit)
	}
}

@(private)
reclaim :: proc(p: ^Pass, before: u64, vacuum: bool) -> bool {
	db := &p.w.db
	mode := one_integer(db, "PRAGMA auto_vacuum") or_return
	ran := false
	if vacuum {
		if mode == 2 {
			run(db, "PRAGMA incremental_vacuum(64)") or_return
			ran = true
		}
		run(db, "PRAGMA wal_checkpoint(PASSIVE)") or_return
	}
	free := one_integer(db, "PRAGMA freelist_count") or_return
	page := one_integer(db, "PRAGMA page_size") or_return
	s, code := gsl.stat_at(p.w.directory, p.w.leaf)
	after := s.size if code == 0 else 0
	names := [3]string{"none", "full", "incremental"}
	p.out.reclamation = {
		present     = true,
		action      = "incrementalVacuum" if ran else "none",
		auto_vacuum = names[mode] if mode >= 0 && mode < 3 else "unknown",
		before      = before,
		after       = after,
		reclaimed   = before - min(before, after),
		reusable    = u64(max(free, 0)) * u64(max(page, 0)),
	}
	return true
}

@(private)
busy_or :: proc(db: ^Db, other: gs.Store_State) -> gs.Store_State {
	// SQLITE_BUSY and SQLITE_LOCKED.
	return .Busy if db.code & 0xff == 5 || db.code & 0xff == 6 else other
}

// Admit the database, open it and run the passes.
@(private)
store_pass :: proc(p: ^Pass) -> gs.Store_State {
	w, r := p.w, p.r
	slash := strings.last_index_byte(r.database, '/')
	if slash <= 0 {return .Unsupported}
	parent, leaf := r.database[:slash], r.database[slash + 1:]
	parent_c, parent_err := strings.clone_to_cstring(parent, p.scratch)
	if parent_err != nil {return .Failed}
	w.directory = i32(posix.open(parent_c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if w.directory < 0 {return .Absent if gcrm_errno()^ == ENOENT else .Unsupported}
	w.leaf = leaf
	euid := u32(posix.geteuid())
	dir, dir_ok := gsl.stat_fd(w.directory)
	if !dir_ok {return .Unsupported}
	if expected, bound := r.parent.?; bound && (expected.device != dir.dev || expected.inode != dir.ino) {
		return .Unsupported
	}
	file, code := gsl.stat_at(w.directory, leaf)
	if code == ENOENT {return .Absent}
	if dir.uid != euid || dir.mode & 0o077 != 0 {return .Unsupported}
	if code != 0 || gsl.kind_of(file) != .Regular || file.uid != euid || file.links != 1 || file.mode & 0o022 != 0 {
		return .Unsupported
	}
	w.file = file

	results := gs.state_of(r.results) == .Active
	messages := r.independent && gs.state_of(r.messages) == .Active
	if !results && !messages {return .Done}
	canonical, canonical_ok := gsl.canonical_directory(parent, p.scratch)
	// A link on the way is refused before the owner lock would be created
	// behind it.
	if !canonical_ok || canonical != parent {return .Unsupported}
	p.store_dir = canonical
	apply := r.mode == .Apply

	if apply {
		token, status := st.acquire(&w.owner, w.directory, dir.dev, dir.ino)
		if status.reason != .None {return .Busy if status.reason == .Busy else .Unsupported}
		w.token, w.held = token, true
	}
	name, flags := r.database, OPEN_READWRITE | OPEN_NOFOLLOW
	if !apply {
		flags = OPEN_READONLY | OPEN_NOFOLLOW
		has_log := false
		for suffix in ([2]string{"-wal", "-journal"}) {
			side, err := strings.concatenate({leaf, suffix}, p.scratch)
			if err != nil {return .Failed}
			_, side_code := gsl.stat_at(w.directory, side)
			has_log |= side_code != ENOENT
		}
		if !has_log {
			uri, uri_ok := immutable_uri(r.database, p.scratch)
			if !uri_ok {return .Failed}
			name, flags = uri, OPEN_READONLY | OPEN_URI
		}
	}
	db := &w.db
	db.allocator = p.scratch
	if !db_open(db, name, flags) {return busy_or(db, .Unsupported)}
	if !same_file(w) {return .Failed}
	if apply {
		for pragma in ([]cstring{"PRAGMA foreign_keys=ON", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA secure_delete=ON"}) {
			if !run(db, pragma) {return busy_or(db, .Unsupported)}
		}
	} else if !run(db, "BEGIN") {
		return busy_or(db, .Unsupported)
	}
	schema, admitted := admit_schema(db)
	if !admitted {return busy_or(db, .Unsupported)}
	p.schema = schema

	attempted := 0
	if apply {
		raise_descriptor_limit()
		resumed, ok := resume_pending(p)
		if !ok {return .Failed}
		attempted = resumed
	} else if results {
		spent, ok := pending_attempts(p)
		if !ok {return .Failed}
		attempted = spent
	}
	if results {
		state := category(p, .Results, max(gs.FAMILY_WORK_LIMIT - attempted, 0))
		if state != .Done {return state}
	}
	if messages {
		state := category(p, .Messages, gs.FAMILY_WORK_LIMIT)
		if state != .Done {return state}
	}
	if apply && (stopping(r.stop) || !reclaim(p, file.size, results)) {return .Failed}
	pending, listed := list_pending(p)
	if !listed {return .Failed}
	if results {p.out.results.pending = pending}
	return .Done
}

// Apply or preview results and messages retention on one session store. The
// strings and slices of `out` belong to `allocator`, which must be an arena.
run_store :: proc(r: Store_Request, allocator: mem.Allocator) -> (out: gs.Store_Run) {
	out.state = .Failed
	scratch, family: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return}
	defer virtual.arena_destroy(&scratch)
	if virtual.arena_init_growing(&family) != nil {return}
	defer virtual.arena_destroy(&family)
	w := Writer{directory = -1}
	defer writer_end(&w)
	p := Pass {
		r         = r,
		w         = &w,
		out       = &out,
		allocator = allocator,
		scratch   = virtual.arena_allocator(&scratch),
		family    = &family,
	}
	p.results_listed.allocator = p.scratch
	p.messages_listed.allocator = p.scratch
	p.skipped.allocator = p.scratch
	p.retired.allocator = p.scratch
	state := store_pass(&p)
	if r.stop != nil && state != .Done && .Tombstones in p.schema.tables {
		if pending, counted := list_pending(&p); counted {out.results.pending = pending}
	}
	// What was committed before a failure is reported.
	families, families_ok := publish_families(&p, p.results_listed[:])
	messages, messages_ok := publish_families(&p, p.messages_listed[:])
	skipped, skipped_ok := publish_skipped(&p)
	published := families_ok && messages_ok && skipped_ok
	out.results.families = families
	out.messages.families = messages
	out.skipped = skipped
	out.state = state if published else .Failed
	return
}
