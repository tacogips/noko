#+build darwin
package instances

// Selected source and ordered command history of the local instance commands
// (docs/migration/noko-local-instance-execution.md). Format version 3 adds
// three tables beside the unchanged instance rows. Only the first write of this
// file upgrades an older image, and ordinary writes keep every new record.
//
// Every decision belongs to the caller's visitor over one locked projection.
// The visitor must not reenter the store. SQL handles never leave the package.

import "core:mem"
import x "../instanceexecution"

@(private)
SELECTIONS_SCHEMA :: "CREATE TABLE selections (profile TEXT NOT NULL, scope INTEGER NOT NULL CHECK(scope IN (0,1)), identity TEXT NOT NULL, revision INTEGER NOT NULL CHECK(revision>0), source BLOB NOT NULL CHECK(length(source) BETWEEN 1 AND 1048576), workflow_revision BLOB NOT NULL CHECK(length(workflow_revision)=32), plan_instance BLOB NOT NULL CHECK(length(plan_instance)=32), PRIMARY KEY(profile,scope,identity)) STRICT, WITHOUT ROWID"

@(private)
EXECUTIONS_SCHEMA :: "CREATE TABLE executions (session INTEGER NOT NULL PRIMARY KEY CHECK(session>0), profile TEXT NOT NULL, scope INTEGER NOT NULL CHECK(scope IN (0,1)), identity TEXT NOT NULL, retired INTEGER NOT NULL CHECK(retired IN (0,1)), revision INTEGER NOT NULL CHECK(revision>0), workflow_revision BLOB NOT NULL CHECK(length(workflow_revision)=32), plan_instance BLOB NOT NULL CHECK(length(plan_instance)=32), phase INTEGER NOT NULL CHECK(phase BETWEEN 0 AND 5), reason TEXT NOT NULL CHECK(length(reason)<=128)) STRICT, WITHOUT ROWID"

// The last allocated session, so a rolled back reservation is never reused.
@(private)
SESSIONS_SCHEMA :: "CREATE TABLE sessions (id INTEGER NOT NULL PRIMARY KEY CHECK(id=1), last INTEGER NOT NULL CHECK(last>=0)) STRICT, WITHOUT ROWID"

@(private)
MAX_KEY_HISTORY :: 4096
// The settled runs of the current birth that stay listed. Older settled runs and
// those of removed births are dropped by the next write; their journals stay and
// their session ids read as absent.
@(private)
SETTLED_KEPT :: 100

// One indexed command of the addressed key, in admission order.
Execution :: struct {
	record:  x.Record,
	retired: bool, // admitted before the live identity was removed
	reason:  Text, // the first accepted cancellation label
}

// Owned by the store for the duration of one visitor call.
Key_View :: struct {
	live:      bool,
	row:       Instance,
	selection: x.Selection,
	source:    []u8, // selected bytes, borrowed
	root_fd: i32, // borrowed pinned store descriptor for relative observation
	configuration: string, // stored document, borrowed, empty for none
	history:   []Execution,
	next:      u64, // zero when sessions are exhausted
}

// What the visitor wants published. .None and .Signal publish nothing.
Change :: struct {
	effect:     x.Effect,
	record:     x.Record,
	selection:  x.Selection,
	source:     []u8, // Select only, borrowed until the transaction returns
	reason:     Text,
	set_reason: bool,
}

Visitor :: #type proc(ctx: rawptr, p: ^Key_View) -> Change

// Read the operator's private definition once and apply Create's admission. The
// caller owns source on success.
read_selection :: proc(path, workflow: string, allocator := context.allocator) -> (source: []u8, binding: Binding, why: Error) {
	source = read_definition(path, allocator) or_return
	binding, why = admit_source_bytes(source, workflow, allocator)
	if why != .None {
		delete(source, allocator)
		source = nil
	}
	return
}

when ODIN_TEST {
	// Closes of this thread that a statement left open made fail. No product
	// build has this.
	@(private, thread_local)
	failed_closes: int
}

// One transaction over one key. write takes the writer lock and may publish.
execution_transact :: proc(
	target: Target, identity: string, write: bool, pin: ^Root_Pin, ctx: rawptr, visit: Visitor,
	allocator := context.allocator,
) -> Error {
	if !path_ok(target.root) || !public_id(target.profile) || !public_id(identity) || visit == nil { return .Invalid_Input }
	dir, device, why := open_root(target.root)
	if why != .None { return why }
	defer _ = close_fd(dir)
	meta, ok := fd_meta(dir)
	if !ok { return .IO }
	if pin != nil {
		if pin.inode == 0 {
			pin^ = {meta.device, meta.inode}
		} else if pin.device != meta.device || pin.inode != meta.inode {
			return .Unsafe
		}
	}
	if write {
		if locked := lock_writer(dir); locked != .None { return locked }
	}
	// The transaction reads private settings and environment values. The
	// allocator wrapper scrubs the image and the decoded row backing.
	backing := allocator
	scrub := mem.Allocator{procedure = wiping, data = &backing}
	image := read_image(dir, device, scrub) or_return
	defer delete(image, scrub)
	db: rawptr
	defer if db != nil {
		closed := sqlite3_close(db)
		when ODIN_TEST {if closed != SQLITE_OK {failed_closes += 1}}
		_ = closed
	}
	version := 2
	rows, rows_err := make([dynamic]Row, 0, 0, scrub)
	if rows_err != nil { return .Resource }
	defer delete(rows)
	if image != nil {
		db, version = db_from_image(image) or_return
		db_rows(db, version, &rows) or_return
	}
	history, history_err := make([dynamic]Execution, 0, 0, allocator)
	if history_err != nil { return .Resource }
	defer delete(history)
	p := Key_View{next = 1, root_fd = dir}
	want := Text{}
	want, _ = text_make(identity)
	key_profile, _ := text_make(target.profile)
	// lifetime: owned by this call, borrowed by the visitor, wiped before release.
	document: string
	defer if len(document) > 0 {
		mem.zero_explicit(raw_data(document), len(document))
		delete(document, allocator)
	}
	for &row in rows {
		if text_string(&row.profile) == target.profile && row.scope == target.scope && row.identity == want {
			p.live = !row.deleted
			p.row = instance_of(&row)
			if has_configurations(version) {
				document = db_document(db, &key_profile, target.scope, &want, allocator) or_return
				p.configuration = document
			}
			break
		}
	}
	source: []u8
	defer delete(source, scrub)
	if has_executions(version) {
		p.selection, source = db_selection(db, &key_profile, target.scope, &want, scrub) or_return
		db_history(db, &key_profile, target.scope, &want, &history) or_return
		last := db_last_session(db) or_return
		p.next = last + 1 if last < x.MAX_SESSION else 0
	}
	p.source = source
	p.history = history[:]
	change := visit(ctx, &p)
	if change.effect == .None || change.effect == .Signal { return .None }
	if !write { return .Invalid_Input }
	// Before any migration or statement: the bytes of a selection are bounded,
	// and their length is narrowed for SQLite later.
	if change.effect == .Select {
		if len(change.source) == 0 { return .Invalid_Input }
		if len(change.source) > MAX_DEFINITION { return .Limit }
	}
	// Refuse the admission that would make this history unreadable.
	if change.effect == .Reserve && retained_runs(history[:]) >= MAX_KEY_HISTORY { return .Limit }
	if db != nil && has_configurations(version) {
		// The instance and configuration tables stay as they are.
		if !has_executions(version) && !(db_add_executions(db) && db_exec(db, "PRAGMA user_version=5")) { return .IO }
	} else if db == nil || version != 3 {
		upgraded := db_upgrade(rows[:]) or_return
		if db != nil { _ = sqlite3_close(db) }
		db = upgraded
	}
	// The change and the compaction are published together or not at all.
	if !db_apply(db, &key_profile, target.scope, &want, &change) { return .IO }
	if !db_compact(db, &key_profile, target.scope, &want) { return .IO }
	return publish_db(dir, db)
}

// The rows of one key that compaction leaves: every reservation, retired or
// not, and the listed settled runs.
@(private)
retained_runs :: proc(history: []Execution) -> int {
	reserved, settled := 0, 0
	for item in history {
		if x.active(item.record.phase) {
			reserved += 1
		} else if !item.retired {
			settled += 1
		}
	}
	return reserved + min(settled, SETTLED_KEPT)
}

// Drop the settled rows of one key that no listing can show. A reservation is
// never dropped. Phases above cancelling are the settled ones.
@(private)
db_compact :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text) -> bool {
	stmt, ok := db_keyed(db, "DELETE FROM executions WHERE profile=?1 AND scope=?2 AND identity=?3 AND phase>?4 AND (retired=1 OR session NOT IN (SELECT session FROM executions WHERE profile=?1 AND scope=?2 AND identity=?3 AND retired=0 AND phase>?4 ORDER BY session DESC LIMIT ?5))", profile, scope, identity)
	if !ok { return false }
	defer sqlite3_finalize(stmt)
	return sqlite3_bind_int64(stmt, 4, i64(x.Phase.Cancelling)) == SQLITE_OK &&
		sqlite3_bind_int64(stmt, 5, SETTLED_KEPT) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_DONE
}

// Serialize and publish one complete image.
@(private)
publish_db :: proc(dir: i32, db: rawptr) -> Error {
	size: i64
	data := sqlite3_serialize(db, "main", &size, 0)
	if data == nil { return .Resource }
	defer sqlite3_free(data)
	if size <= 0 { return .Resource }
	if size > MAX_IMAGE { return .Limit }
	return publish(dir, ([^]u8)(data)[:int(size)])
}

@(private)
db_upgrade :: proc(rows: []Row) -> (db: rawptr, why: Error) {
	db = db_create() or_return
	ok := db_add_executions(db) && db_exec(db, "PRAGMA user_version=3")
	for &row in rows {
		if !ok { break }
		ok = db_write(db, &row, false, false, 0)
	}
	if !ok {
		_ = sqlite3_close(db)
		return nil, .IO
	}
	return db, .None
}

@(private)
db_add_executions :: proc(db: rawptr) -> bool {
	return db_exec(db, SELECTIONS_SCHEMA) && db_exec(db, EXECUTIONS_SCHEMA) && db_exec(db, SESSIONS_SCHEMA) &&
		db_exec(db, "INSERT INTO sessions(id,last) VALUES(1,0)")
}

// A rebind keeps history, refuses a conflicting active execution and retires
// the selected source that no longer matches the new binding.
@(private)
db_rebind :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, allocator: mem.Allocator) -> Error {
	execution_idle(db, profile, scope, identity, allocator) or_return
	stmt, ok := db_keyed(db, "DELETE FROM selections WHERE profile=?1 AND scope=?2 AND identity=?3", profile, scope, identity)
	if !ok { return .IO }
	defer sqlite3_finalize(stmt)
	return .None if sqlite3_step(stmt) == SQLITE_DONE else .IO
}

@(private)
execution_idle :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, allocator: mem.Allocator) -> Error {
	history, err := make([dynamic]Execution, 0, 0, allocator)
	if err != nil { return .Resource }
	defer delete(history)
	db_history(db, profile, scope, identity, &history) or_return
	for item in history {
		if !item.retired && x.active(item.record.phase) { return .Busy }
	}
	return .None
}

// A statement whose first three parameters are the key.
@(private)
db_keyed :: proc(db: rawptr, sql: cstring, profile: ^Text, scope: Scope, identity: ^Text) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return nil, false }
	if !bind_string(stmt, 1, profile) || sqlite3_bind_int64(stmt, 2, i64(scope)) != SQLITE_OK || !bind_string(stmt, 3, identity) {
		_ = sqlite3_finalize(stmt)
		return nil, false
	}
	return stmt, true
}

@(private)
db_selection :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, allocator: mem.Allocator) -> (selection: x.Selection, source: []u8, why: Error) {
	stmt, ok := db_keyed(db, "SELECT revision,source,workflow_revision,plan_instance FROM selections WHERE profile=?1 AND scope=?2 AND identity=?3", profile, scope, identity)
	if !ok { return {}, nil, .Corrupt }
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE { return {}, nil, .None }
	if rc != SQLITE_ROW { return {}, nil, .Corrupt }
	if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER || sqlite3_column_type(stmt, 1) != SQLITE_BLOB { return {}, nil, .Corrupt }
	revision := sqlite3_column_int64(stmt, 0)
	data := sqlite3_column_blob(stmt, 1)
	n := int(sqlite3_column_bytes(stmt, 1))
	if revision < 1 || data == nil || n < 1 || n > MAX_DEFINITION { return {}, nil, .Corrupt }
	selection = {present = true, revision = u64(revision)}
	if !col_digest(stmt, 2, &selection.digests.revision) || !col_digest(stmt, 3, &selection.digests.instance) { return {}, nil, .Corrupt }
	buffer, err := make([]u8, n, allocator)
	if err != nil { return {}, nil, .Resource }
	copy(buffer, ([^]u8)(data)[:n])
	return selection, buffer, .None
}

@(private)
db_history :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, history: ^[dynamic]Execution) -> Error {
	stmt, ok := db_keyed(db, "SELECT session,retired,revision,workflow_revision,plan_instance,phase,reason FROM executions WHERE profile=?1 AND scope=?2 AND identity=?3 ORDER BY session", profile, scope, identity)
	if !ok { return .Corrupt }
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { return .None }
		if rc != SQLITE_ROW || len(history^) >= MAX_KEY_HISTORY { return .Corrupt }
		for col in ([]i32{0, 1, 2, 5}) {
			if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return .Corrupt }
		}
		session, retired := sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1)
		revision, phase := sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 5)
		if session < 1 || retired < 0 || retired > 1 || revision < 1 || phase < 0 || phase > i64(max(x.Phase)) { return .Corrupt }
		item := Execution{record = {session = u64(session), revision = u64(revision), phase = x.Phase(phase)}, retired = retired == 1}
		if !col_digest(stmt, 3, &item.record.selected.revision) || !col_digest(stmt, 4, &item.record.selected.instance) { return .Corrupt }
		reason, got := col_string(stmt, 6)
		if !got || (reason != "" && !public_label(reason)) { return .Corrupt }
		item.reason, _ = text_make(reason)
		if _, err := append(history, item); err != nil { return .Resource }
	}
}

@(private)
db_last_session :: proc(db: rawptr) -> (last: u64, why: Error) {
	stmt: rawptr
	if sqlite3_prepare_v2(db, "SELECT last FROM sessions WHERE id=1", -1, &stmt, nil) != SQLITE_OK { return 0, .Corrupt }
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return 0, .Corrupt }
	value := sqlite3_column_int64(stmt, 0)
	if value < 0 { return 0, .Corrupt }
	return u64(value), .None
}

// Run one statement that must change exactly one row, then release it.
@(private)
db_change_one :: proc(db: rawptr, stmt: rawptr, bound: bool) -> bool {
	defer sqlite3_finalize(stmt)
	return bound && sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db) == 1
}

@(private)
bind_digest :: proc(stmt: rawptr, index: i32, digest: ^[32]u8) -> bool {
	return sqlite3_bind_blob(stmt, index, &digest[0], 32, rawptr(~uintptr(0))) == SQLITE_OK
}

@(private)
db_apply :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, change: ^Change) -> bool {
	record := &change.record
	session := i64(record.session)
	switch change.effect {
	case .None, .Signal:
		return true
	case .Select:
		stmt, ok := db_keyed(db, "INSERT OR REPLACE INTO selections(profile,scope,identity,revision,source,workflow_revision,plan_instance) VALUES(?1,?2,?3,?4,?5,?6,?7)", profile, scope, identity)
		if !ok { return false }
		bound := sqlite3_bind_int64(stmt, 4, i64(change.selection.revision)) == SQLITE_OK &&
			sqlite3_bind_blob(stmt, 5, raw_data(change.source), i32(len(change.source)), rawptr(~uintptr(0))) == SQLITE_OK &&
			bind_digest(stmt, 6, &change.selection.digests.revision) && bind_digest(stmt, 7, &change.selection.digests.instance)
		return db_change_one(db, stmt, bound)
	case .Reserve:
		stmt, ok := db_keyed(db, "INSERT INTO executions(profile,scope,identity,session,retired,revision,workflow_revision,plan_instance,phase,reason) VALUES(?1,?2,?3,?4,0,?5,?6,?7,?8,'')", profile, scope, identity)
		if !ok { return false }
		bound := sqlite3_bind_int64(stmt, 4, session) == SQLITE_OK && sqlite3_bind_int64(stmt, 5, i64(record.revision)) == SQLITE_OK &&
			bind_digest(stmt, 6, &record.selected.revision) && bind_digest(stmt, 7, &record.selected.instance) &&
			sqlite3_bind_int64(stmt, 8, i64(record.phase)) == SQLITE_OK
		if !db_change_one(db, stmt, bound) { return false }
		counter: rawptr
		if sqlite3_prepare_v2(db, "UPDATE sessions SET last=?1 WHERE id=1 AND last<?1", -1, &counter, nil) != SQLITE_OK { return false }
		return db_change_one(db, counter, sqlite3_bind_int64(counter, 1, session) == SQLITE_OK)
	case .Update:
		stmt, ok := db_keyed(db, "UPDATE executions SET phase=?5,reason=CASE WHEN ?6 THEN ?7 ELSE reason END WHERE profile=?1 AND scope=?2 AND identity=?3 AND session=?4", profile, scope, identity)
		if !ok { return false }
		bound := sqlite3_bind_int64(stmt, 4, session) == SQLITE_OK && sqlite3_bind_int64(stmt, 5, i64(record.phase)) == SQLITE_OK &&
			sqlite3_bind_int64(stmt, 6, 1 if change.set_reason else 0) == SQLITE_OK && bind_string(stmt, 7, &change.reason)
		return db_change_one(db, stmt, bound)
	case .Release:
		stmt, ok := db_keyed(db, "DELETE FROM executions WHERE profile=?1 AND scope=?2 AND identity=?3 AND session=?4", profile, scope, identity)
		if !ok { return false }
		return db_change_one(db, stmt, sqlite3_bind_int64(stmt, 4, session) == SQLITE_OK)
	}
	return false
}

// A removed identity keeps its history for its reservation owner only. A later
// recreation starts unselected with an empty listing.
@(private)
db_retire :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text) -> bool {
	for sql in ([]cstring{
		"DELETE FROM selections WHERE profile=?1 AND scope=?2 AND identity=?3",
		"UPDATE executions SET retired=1 WHERE profile=?1 AND scope=?2 AND identity=?3",
	}) {
		stmt, ok := db_keyed(db, sql, profile, scope, identity)
		if !ok { return false }
		done := sqlite3_step(stmt) == SQLITE_DONE
		_ = sqlite3_finalize(stmt)
		if !done { return false }
	}
	return true
}
