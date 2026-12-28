#+build darwin
// Package routinestore is the one synchronous operator API of the routine registry.
//
// One SQLite database under an explicit private directory (mode 0700) holds the
// routines and their durable request receipts. Every decision comes from
// odin/routine. This package adds custody, one immediate transaction and the
// receipt. It assumes cooperating local owners and working SQLite locks and
// sync. A reader never creates or repairs.
package routinestore

import "core:crypto"
import "core:mem"
import "core:os"
import "core:sys/posix"
import routine ".."
import "../../sqlitefile"

// Verification builds only. A production build has no fault input at all.
FAULTS :: #config(ROUTINE_FAULTS, false)

@(private)
Fault :: enum u8 {
	None,
	Fail_Receipt,
	Exit_Before_Commit,
	Exit_After_Commit,
	Reconcile_Commit,
}

@(private)
fault: Fault
@(private)
fault_reached: bool

// One owned record. Its strings borrow backing until destroy.
Snapshot :: struct {
	record:    routine.Record,
	backing:   []u8,
	allocator: mem.Allocator,
}

// bound_device and bound_inode identify the directory this listing read, also
// for an empty page. They are zero when there is no page, which names nothing.
Page :: struct {
	items:        [dynamic]Snapshot,
	allocator:    mem.Allocator,
	bound_device: u64,
	bound_inode:  u64,
}

Filter :: struct {
	has_status: bool,
	status:     routine.Status,
	workflow:   string, // empty means any
	limit:      int, // 1 to routine.LIST_MAX
}

destroy :: proc(s: ^Snapshot) {
	if s.backing != nil { delete(s.backing, s.allocator) }
	s^ = {}
}

destroy_page :: proc(p: ^Page) {
	for &item in p.items { destroy(&item) }
	delete(p.items)
	p^ = {}
}

@(private)
DB_LEAF :: "routines.db"
@(private)
JOURNAL_LEAF :: "routines.db-journal"
@(private)
PATH_LIMIT :: 1024
@(private)
APPLICATION_ID :: 0x4e4b5254

@(private)
SCHEMA_ROUTINES :: "CREATE TABLE routines (id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow TEXT NOT NULL, status INTEGER NOT NULL, deleted INTEGER NOT NULL CHECK(deleted IN (0,1)), revision INTEGER NOT NULL CHECK(revision>=1), body BLOB NOT NULL) STRICT"
@(private)
SCHEMA_RECEIPTS :: "CREATE TABLE receipts (owner TEXT NOT NULL, request_id TEXT NOT NULL, command BLOB NOT NULL, result BLOB NOT NULL, PRIMARY KEY (owner, request_id)) STRICT"

@(private)
Mode :: enum u8 {
	Read,
	Write,
	Create,
}

@(private)
Identity :: struct {
	dev, ino: u64,
}

@(private)
Handle :: struct {
	root_fd:  i32,
	root_id:  Identity,
	db_id:    Identity,
	root:     [PATH_LIMIT]u8,
	root_len: int,
	db:       rawptr,
}

// ---------------------------------------------------------------------------
// Custody
// ---------------------------------------------------------------------------

@(private)
directory_allowed :: proc(st: posix.stat_t, final: bool) -> bool {
	if !posix.S_ISDIR(st.st_mode) { return false }
	mode := transmute(u16)st.st_mode
	owned := st.st_uid == posix.geteuid()
	if final { return owned && mode & 0o7777 == 0o700 }
	return (owned || st.st_uid == 0) && mode & 0o022 == 0
}

// No-follow walk from "/". missing distinguishes an absent component.
@(private)
walk :: proc(path: string) -> (fd: i32, id: Identity, err: routine.Error) {
	if len(path) < 2 || len(path) > PATH_LIMIT - 32 || path[0] != '/' || path[len(path) - 1] == '/' { return -1, {}, .Unsafe }
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cur < 0 { return -1, {}, .Unsafe }
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] == 0 {
				_ = posix.close(posix.FD(cur))
				return -1, {}, .Unsafe
			}
			continue
		}
		part := path[start:i]
		start = i + 1
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
			_ = posix.close(posix.FD(cur))
			return -1, {}, .Unsafe
		}
		name: [256]u8
		copy(name[:], part)
		next := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		absent := next < 0 && posix.errno() == .ENOENT
		_ = posix.close(posix.FD(cur))
		if next < 0 { return -1, {}, .Missing_Store if absent else .Unsafe }
		st: posix.stat_t
		if posix.fstat(posix.FD(next), &st) != .OK || !directory_allowed(st, i == len(path)) {
			_ = posix.close(posix.FD(next))
			return -1, {}, .Unsafe
		}
		if i == len(path) { return next, Identity{u64(st.st_dev), u64(st.st_ino)}, .None }
		cur = next
	}
	return -1, {}, .Unsafe
}

// An owned, private, single-link regular file below the pinned root.
@(private)
leaf_check :: proc(dir: i32, name: cstring) -> (id: Identity, exists: bool, err: routine.Error) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT { return {}, false, .None }
		return {}, false, .Unsafe
	}
	mode := transmute(u16)st.st_mode
	if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || mode & 0o7777 != 0o600 || st.st_nlink != 1 {
		return {}, true, .Unsafe
	}
	return Identity{u64(st.st_dev), u64(st.st_ino)}, true, .None
}

// Only the database and its journal may be present.
@(private)
entries_allowed :: proc(fd: i32) -> bool {
	dup := posix.dup(posix.FD(fd))
	if dup < 0 { return false }
	dir := posix.fdopendir(dup)
	if dir == nil {
		_ = posix.close(dup)
		return false
	}
	defer _ = posix.closedir(dir)
	posix.rewinddir(dir)
	for {
		item := posix.readdir(dir)
		if item == nil { return true }
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf != "." && leaf != ".." && leaf != DB_LEAF && leaf != JOURNAL_LEAF { return false }
	}
}

when ODIN_TEST {
	// A host test swaps the path only while SQLite opens it: false before the
	// open, true right after it. No product build has this variable.
	@(private, thread_local)
	around_open: proc(opened: bool)
}

// The root path must still name the pinned directory and database.
@(private)
still_bound :: proc(h: ^Handle) -> routine.Error {
	fd, id, err := walk(string(h.root[:h.root_len]))
	if err != .None { return err }
	if posix.close(posix.FD(fd)) != .OK { return .Storage }
	if id != h.root_id { return .Unsafe }
	db, exists, lerr := leaf_check(h.root_fd, DB_LEAF)
	if lerr != .None || !exists || db != h.db_id { return .Unsafe }
	return .None
}

// ---------------------------------------------------------------------------
// SQL helpers
// ---------------------------------------------------------------------------

@(private)
sql_error :: proc(rc: i32) -> routine.Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_NOMEM:
		return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	}
	return .Storage
}

@(private)
Arg :: union {
	i64,
	string,
	[]u8,
}

// Arguments stay alive until the statement is finalized, so SQLite borrows them.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (rawptr, routine.Error) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK { return nil, sql_error(rc) }
	// A nil pointer would bind NULL, so empty values point at this byte.
	@(static) empty: u8
	for a, i in args {
		index := i32(i + 1)
		switch v in a {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			data := raw_data(v)
			if len(v) == 0 { data = &empty }
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), nil)
		case []u8:
			data := raw_data(v)
			if len(v) == 0 { data = &empty }
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), nil)
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, sql_error(rc)
		}
	}
	return stmt, .None
}

// One statement that returns no rows. changed counts the rows it touched.
@(private)
run :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (changed: int, err: routine.Error) {
	stmt := prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	changed = int(sqlite3_changes(db))
	fin := sqlite3_finalize(stmt)
	if rc == SQLITE_ROW {
		// Pragmas that echo their new value.
		return 0, .None
	}
	if rc != SQLITE_DONE { return 0, sql_error(rc) }
	return changed, sql_error(fin)
}

@(private)
scalar :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (value: i64, err: routine.Error) {
	stmt := prepare(db, sql, args) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW { return 0, sql_error(rc) if rc != SQLITE_DONE else .Corrupt }
	if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return 0, .Corrupt }
	return sqlite3_column_int64(stmt, 0), .None
}

// Borrowed until the next step or finalize.
@(private)
column_bytes :: proc(stmt: rawptr, col: i32, kind: i32) -> ([]u8, bool) {
	if sqlite3_column_type(stmt, col) != kind { return nil, false }
	data := sqlite3_column_blob(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > routine.RECORD_MAX || (n > 0 && data == nil) { return nil, false }
	return ([^]u8)(data)[:n], true
}

// ---------------------------------------------------------------------------
// Open and close
// ---------------------------------------------------------------------------

@(private)
close_handle :: proc(h: ^Handle) -> bool {
	closed := true
	if h.db != nil { closed = sqlite3_close(h.db) == SQLITE_OK }
	if h.root_fd >= 0 { closed = (posix.close(posix.FD(h.root_fd)) == .OK) && closed }
	h^ = {}
	h.root_fd = -1
	return closed
}

@(private)
open_handle :: proc(h: ^Handle, root: string, mode: Mode) -> routine.Error {
	h^ = {}
	h.root_fd = -1
	fd, id := walk(root) or_return
	h.root_fd, h.root_id = fd, id
	h.root_len = copy(h.root[:], root)
	err := open_inner(h, mode)
	if err != .None { close_handle(h) }
	return err
}

@(private)
open_inner :: proc(h: ^Handle, mode: Mode) -> routine.Error {
	if !entries_allowed(h.root_fd) { return .Unsafe }
	db_id, exists := leaf_check(h.root_fd, DB_LEAF) or_return
	_, journal := leaf_check(h.root_fd, JOURNAL_LEAF) or_return
	if !exists {
		if journal { return .Unsafe }
		if mode != .Create { return .Missing_Store }
		made := posix.openat(posix.FD(h.root_fd), DB_LEAF, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if i32(made) >= 0 {
			_ = posix.fchmod(made, {.IRUSR, .IWUSR})
			_ = posix.close(made)
		} else if posix.errno() != .EEXIST {
			return .Storage
		}
		db_id, exists = leaf_check(h.root_fd, DB_LEAF) or_return
		if !exists { return .Unsafe }
	}
	h.db_id = db_id

	path: [PATH_LIMIT]u8
	n := copy(path[:], h.root[:h.root_len])
	n += copy(path[n:], "/")
	n += copy(path[n:], DB_LEAF)
	flags: i32 = SQLITE_OPEN_READONLY if mode == .Read else SQLITE_OPEN_READWRITE
	when ODIN_TEST { if around_open != nil { around_open(false) } }
	rc := sqlite3_open_v2(cstring(&path[0]), &h.db, flags, sqlitefile.VFS)
	when ODIN_TEST { if around_open != nil { around_open(true) } }
	if rc != SQLITE_OK { return .Storage }
	// Before the first statement: nothing is read from or written to another file.
	if !sqlitefile.opened_file_is(h.db, h.db_id.dev, h.db_id.ino) { return .Unsafe }
	defensive: i32
	if sqlite3_db_config(h.db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 { return .Storage }
	for pragma in ([]cstring{"PRAGMA busy_timeout=5000", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		_ = run(h.db, pragma) or_return
	}
	still_bound(h) or_return
	if mode == .Create { initialize(h.db) or_return }
	return validate(h.db)
}

// Initialize a never used database under the write lock. A database with any
// content is left alone and judged by validate.
@(private)
initialize :: proc(db: rawptr) -> routine.Error {
	_ = run(db, "BEGIN IMMEDIATE") or_return
	done := false
	defer if !done { _, _ = run(db, "ROLLBACK") }
	objects := scalar(db, "SELECT count(*) FROM sqlite_master") or_return
	application := scalar(db, "PRAGMA application_id") or_return
	if objects == 0 && application == 0 {
		_ = run(db, SCHEMA_ROUTINES) or_return
		_ = run(db, SCHEMA_RECEIPTS) or_return
		_ = run(db, "PRAGMA application_id=1313559124") or_return
		_ = run(db, "PRAGMA user_version=1") or_return
	}
	_ = run(db, "COMMIT") or_return
	done = true
	return .None
}

@(private)
validate :: proc(db: rawptr) -> routine.Error {
	application := scalar(db, "PRAGMA application_id") or_return
	version := scalar(db, "PRAGMA user_version") or_return
	exact := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql IN (?1, ?2)", {string(SCHEMA_ROUTINES), string(SCHEMA_RECEIPTS)}) or_return
	foreign_objects := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('routines','receipts')) OR (type='index' AND sql IS NOT NULL)") or_return
	if application != APPLICATION_ID || version != 1 || exact != 2 || foreign_objects != 0 { return .Corrupt }
	return .None
}

// ---------------------------------------------------------------------------
// Rows and receipts
// ---------------------------------------------------------------------------

@(private)
own_record :: proc(body: []u8, allocator: mem.Allocator) -> (Snapshot, routine.Error) {
	backing, aerr := make([]u8, len(body), allocator)
	if aerr != nil || len(backing) != len(body) { return {}, .Out_Of_Memory }
	copy(backing, body)
	rec, ok := routine.decode_record(backing)
	if !ok {
		delete(backing, allocator)
		return {}, .Corrupt
	}
	return Snapshot{record = rec, backing = backing, allocator = allocator}, .None
}

// The stored columns must agree with the validated body.
@(private)
row_snapshot :: proc(stmt: rawptr, allocator: mem.Allocator) -> (result: Snapshot, err: routine.Error) {
	owner, ok1 := column_bytes(stmt, 0, SQLITE_TEXT)
	id, ok2 := column_bytes(stmt, 1, SQLITE_TEXT)
	workflow, ok3 := column_bytes(stmt, 2, SQLITE_TEXT)
	body, ok4 := column_bytes(stmt, 6, SQLITE_BLOB)
	if !ok1 || !ok2 || !ok3 || !ok4 { return {}, .Corrupt }
	status := sqlite3_column_int64(stmt, 3)
	deleted := sqlite3_column_int64(stmt, 4)
	revision := sqlite3_column_int64(stmt, 5)
	// Compare the text columns before another call can move them.
	snap := own_record(body, allocator) or_return
	r := snap.record
	if r.owner != string(owner) || r.id != string(id) || r.workflow != string(workflow) ||
	   i64(r.status) != status || i64(r.deleted) != deleted || r.revision != revision {
		destroy(&snap)
		return {}, .Corrupt
	}
	return snap, .None
}

@(private)
SELECT_ONE :: "SELECT owner, id, workflow, status, deleted, revision, body FROM routines WHERE id=?1 AND (?3=1 OR owner=?2)"

// Admin may load any valid row. An unowned encoding fails validation as Corrupt.
@(private)
load :: proc(db: rawptr, owner, id: string, allocator: mem.Allocator, admin := false) -> (Snapshot, routine.Error) {
	stmt, perr := prepare(db, SELECT_ONE, {id, owner, i64(admin)})
	if perr != .None { return {}, perr }
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE { return {}, .Missing }
	if rc != SQLITE_ROW { return {}, sql_error(rc) }
	return row_snapshot(stmt, allocator)
}

@(private)
find_receipt :: proc(db: rawptr, owner, request_id: string, command: []u8, allocator: mem.Allocator) -> (snap: Snapshot, verdict: routine.Receipt_Verdict, err: routine.Error) {
	stmt := prepare(db, "SELECT command, result FROM receipts WHERE owner=?1 AND request_id=?2", {owner, request_id}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE { return {}, routine.receipt_verdict(false, false), .None }
	if rc != SQLITE_ROW { return {}, .Fresh, sql_error(rc) }
	stored, ok := column_bytes(stmt, 0, SQLITE_BLOB)
	if !ok { return {}, .Fresh, .Corrupt }
	verdict = routine.receipt_verdict(true, string(stored) == string(command))
	if verdict != .Replay { return {}, verdict, .None }
	body, bok := column_bytes(stmt, 1, SQLITE_BLOB)
	if !bok { return {}, .Fresh, .Corrupt }
	snap = own_record(body, allocator) or_return
	return snap, verdict, .None
}

@(private)
encode :: proc(owner, request_id: string, c: routine.Command, out: []u8) -> ([]u8, routine.Error) {
	if !routine.text_valid(owner, routine.OWNER_MAX, true) || !routine.hex_id_valid(request_id) || !routine.command_valid(c) {
		return nil, .Invalid
	}
	n, ok := routine.encode_command(c, out)
	if !ok { return nil, .Invalid }
	return out[:n], .None
}

// ---------------------------------------------------------------------------
// Operator API
// ---------------------------------------------------------------------------

// Read-only receipt probe before any catalog work. apply checks again under the
// writer, so this answer is only a shortcut. owner is the acting identity that
// keys receipts. admin is its current authority, rechecked on every replay.
replay :: proc(root, owner, request_id: string, c: routine.Command, allocator := context.allocator, admin := false) -> (snap: Snapshot, found: bool, err: routine.Error) {
	if c.mode == .Bound { return {}, false, .Unapproved }
	return replay_inner(root, owner, request_id, c, allocator, admin)
}

@(private)
replay_inner :: proc(root, owner, request_id: string, c: routine.Command, allocator: mem.Allocator, admin: bool) -> (snap: Snapshot, found: bool, err: routine.Error) {
	buf: [routine.COMMAND_MAX]u8
	command := encode(owner, request_id, c, buf[:]) or_return
	h: Handle
	if oerr := open_handle(&h, root, .Read); oerr != .None {
		// An uninitialized store holds no receipt. apply reports anything else.
		if c.mode != .Bound && (oerr == .Missing_Store || oerr == .Corrupt || oerr == .Storage) { return {}, false, .None }
		return {}, false, oerr
	}
	defer close_handle(&h)
	got, verdict := find_receipt(h.db, owner, request_id, command, allocator) or_return
	switch verdict {
	case .Fresh:
		return {}, false, .None
	case .Replay:
		if !routine.visible(got.record.owner, owner, admin) {
			destroy(&got)
			return {}, true, .Missing
		}
		if c.mode == .Bound && !bound_receipt_matches(got.record, owner, c) {
			destroy(&got)
			return {}, true, .Corrupt
		}
		if c.mode == .Bound && !close_handle(&h) {
			destroy(&got)
			return {}, true, .Storage
		}
		return got, true, .None
	case .Conflict:
		return {}, true, .Request_Conflict
	}
	return {}, false, .Corrupt
}

// Decide and commit one write with its receipt. link is the current admitted
// catalog selection or nil. The caller holds the catalog owner until return.
apply :: proc(root, owner, request_id: string, c: routine.Command, now_ms: i64, link: ^routine.Link, allocator := context.allocator, admin := false) -> (Snapshot, routine.Error) {
	id: [routine.ID_BYTES]u8
	random_id(&id)
	return apply_with_id(root, owner, request_id, c, string(id[:]), now_ms, link, allocator, admin)
}

@(private)
random_id :: proc(id: ^[routine.ID_BYTES]u8) {
	raw: [routine.ID_BYTES / 2]u8
	crypto.rand_bytes(raw[:])
	HEX := "0123456789abcdef"
	for b, i in raw {
		id[2 * i] = HEX[b >> 4]
		id[2 * i + 1] = HEX[b & 15]
	}
}

when ODIN_TEST {
	// A host test makes two stores that hold one routine id with different
	// bindings. No product build has this procedure.
	test_apply_with_id :: proc(root, owner, request_id: string, c: routine.Command, new_id: string, now_ms: i64, link: ^routine.Link, allocator := context.allocator) -> (Snapshot, routine.Error) {
		return apply_with_id(root, owner, request_id, c, new_id, now_ms, link, allocator)
	}
}

@(private)
apply_with_id :: proc(root, owner, request_id: string, c: routine.Command, new_id: string, now_ms: i64, link: ^routine.Link, allocator: mem.Allocator, admin := false) -> (result: Snapshot, err: routine.Error) {
	if c.mode != .Ordinary { return {}, .Unapproved }
	return apply_inner(root, owner, request_id, c, new_id, now_ms, link, allocator, admin, nil, nil, nil)
}

@(private)
apply_inner :: proc(root, owner, request_id: string, c: routine.Command, new_id: string, now_ms: i64, link: ^routine.Link, allocator: mem.Allocator, admin: bool,
	bound: ^Bound_Write, disposition: ^Bound_Disposition, intent: ^Intent_Write) -> (result: Snapshot, err: routine.Error) {
	if FAULTS { load_fault() }
	buf: [routine.COMMAND_MAX]u8
	command := encode(owner, request_id, c, buf[:]) or_return
	h: Handle
	open_handle(&h, root, .Create if c.action == .Create else .Write) or_return
	transaction := false
	snap, failure := apply_transaction(&h, &transaction, owner, request_id, c, new_id, now_ms, link,
		allocator, admin, bound, disposition, intent, command)
	rolled_back := routine.Error.None
	if transaction && h.db != nil { _, rolled_back = run(h.db, "ROLLBACK") }
	closed := close_handle(&h)
	if (bound != nil || intent != nil) && (!closed || rolled_back != .None) {
		if disposition != nil && (disposition^ == .FreshCommitted || disposition^ == .Reconciled) {
			disposition^ = .Committed_Unreleased
		} else if disposition != nil {
			disposition^ = .Refused
		} else if snap.backing != nil {
			// An intent create was delivered by the transaction before cleanup failed.
			return snap, .Unknown
		}
		destroy(&snap)
		return {}, .Storage
	}
	return snap, failure
}

@(private)
apply_transaction :: proc(h: ^Handle, transaction: ^bool, owner, request_id: string, c: routine.Command, new_id: string,
	now_ms: i64, link: ^routine.Link, allocator: mem.Allocator, admin: bool, bound: ^Bound_Write,
	disposition: ^Bound_Disposition, intent: ^Intent_Write, command: []u8) -> (result: Snapshot, err: routine.Error) {
	if fault == .Fail_Receipt {
		_ = run(h.db, "CREATE TEMP TRIGGER routine_fault BEFORE INSERT ON receipts BEGIN SELECT RAISE(ABORT, 'ROUTINE_PRIVATE_DETAIL'); END") or_return
	}

	if intent != nil && (identity(h.root_id) != intent.directory || !intent.fence(intent.data)) { return {}, .Unapproved }
	_ = run(h.db, "BEGIN IMMEDIATE") or_return
	transaction^ = true

	stored, verdict := find_receipt(h.db, owner, request_id, command, allocator) or_return
	if verdict == .Replay {
		if !routine.visible(stored.record.owner, owner, admin) {
			destroy(&stored)
			return {}, .Missing
		}
		if bound != nil {
			if !bound_receipt_matches(stored.record, owner, c) {
				destroy(&stored)
				return {}, .Corrupt
			}
			disposition^ = .Replay
		}
		return stored, .None
	}
	if verdict == .Conflict { return {}, .Request_Conflict }

	prior: Snapshot
	defer destroy(&prior)
	// An accepted edit keeps the stored owner. Create stamps the actor.
	row_owner := owner
	if c.action != .Create {
		prior = load(h.db, owner, c.target, allocator, admin) or_return
		if !routine.visible(prior.record.owner, owner, admin) { return {}, .Missing }
		row_owner = prior.record.owner
	}
	if bound != nil && !bound_write_allowed(bound, h, prior.record, c, owner, request_id) { return {}, .Unapproved }
	next := routine.decide(prior.record, c.action != .Create, c, row_owner, new_id, now_ms, link) or_return

	body: [routine.RECORD_MAX]u8
	n, encoded := routine.encode_record(next, body[:])
	if !encoded { return {}, .Invalid }
	out := own_record(body[:n], allocator) or_return
	keep := false
	defer if !keep { destroy(&out) }

	changed: int
	if c.action == .Create {
		// Never an upsert. A collision fails the whole transaction.
		changed = run(h.db, "INSERT INTO routines (id, owner, workflow, status, deleted, revision, body) VALUES (?1, ?2, ?3, ?4, 0, 1, ?5)",
			{next.id, next.owner, next.workflow, i64(next.status), body[:n]}) or_return
	} else {
		changed = run(h.db, "UPDATE routines SET status=?1, deleted=?2, revision=?3, body=?4 WHERE id=?5 AND owner=?6 AND revision=?7",
			{i64(next.status), i64(next.deleted), next.revision, body[:n], next.id, next.owner, c.expected}) or_return
	}
	receipts, rerr := run(h.db, "INSERT INTO receipts (owner, request_id, command, result) VALUES (?1, ?2, ?3, ?4)",
		{owner, request_id, command, body[:n]})
	if rerr != .None && sqlite3_extended_errcode(h.db) == SQLITE_CONSTRAINT_TRIGGER { fault_reached = true }
	if !routine.commit_allowed(changed, rerr == .None && receipts == 1) {
		return {}, rerr if rerr != .None else .Storage
	}
	still_bound(h) or_return

	if intent != nil && !intent.fence(intent.data) { return {}, .Unapproved }
	if bound != nil && !bound.fence(bound.data) { return {}, .Unapproved }
	if FAULTS && fault == .Exit_Before_Commit { os.exit(91) }
	_, cerr := run(h.db, "COMMIT")
	if FAULTS && fault == .Exit_After_Commit { os.exit(92) }
	if cerr == .None && !(FAULTS && fault == .Reconcile_Commit) {
		transaction^ = false
		if bound != nil { disposition^ = .FreshCommitted }
		keep = true
		return out, .None
	}
	// Uncertain commit: drop the connection and reconcile by receipt.
	_, _ = run(h.db, "ROLLBACK")
	transaction^ = false
	root := h.root
	root_len := h.root_len
	closed := close_handle(h)
	found_snap, found, _ := replay_inner(string(root[:root_len]), owner, request_id, c, allocator, admin)
	if found && found_snap.backing != nil {
		if disposition != nil {
			disposition^ = .Reconciled
			if !closed {
				disposition^ = .Committed_Unreleased
				destroy(&found_snap)
				return {}, .Storage
			}
		}
		return found_snap, .None
	}
	return {}, .Busy if cerr == .Busy else .Unknown
}

@(private)
load_fault :: proc() {
	switch string(posix.getenv("NOKO_ROUTINE_FAULT")) {
	case "fail-receipt":
		fault = .Fail_Receipt
	case "exit-before-commit":
		fault = .Exit_Before_Commit
	case "exit-after-commit":
		fault = .Exit_After_Commit
	case "reconcile-commit":
		fault = .Reconcile_Commit
	}
}

// One live record visible to this actor. Foreign, deleted and absent look the same.
get :: proc(root, owner, id: string, allocator := context.allocator, admin := false) -> (result: Snapshot, err: routine.Error) {
	if !routine.text_valid(owner, routine.OWNER_MAX, true) || !routine.hex_id_valid(id) { return {}, .Invalid }
	h: Handle
	open_handle(&h, root, .Read) or_return
	defer close_handle(&h)
	snap := load(h.db, owner, id, allocator, admin) or_return
	if snap.record.deleted {
		destroy(&snap)
		return {}, .Missing
	}
	return snap, .None
}

// One snapshot read: filtered by visibility first, ordered by binary ID, then limited.
list :: proc(root, owner: string, filter: Filter, allocator := context.allocator, admin := false) -> (page: Page, err: routine.Error) {
	if !routine.text_valid(owner, routine.OWNER_MAX, true) || filter.limit < 1 || filter.limit > routine.LIST_MAX ||
	   (filter.workflow != "" && !routine.workflow_valid(filter.workflow)) {
		return {}, .Invalid
	}
	h: Handle
	open_handle(&h, root, .Read) or_return
	defer close_handle(&h)
	status := i64(filter.status) if filter.has_status else i64(-1)
	stmt := prepare(h.db,
		"SELECT owner, id, workflow, status, deleted, revision, body FROM routines WHERE (?5=1 OR owner=?1) AND deleted=0 AND (?2=-1 OR status=?2) AND (?3='' OR workflow=?3) ORDER BY id LIMIT ?4",
		{owner, status, filter.workflow, i64(filter.limit), i64(admin)}) or_return
	defer _ = sqlite3_finalize(stmt)
	items, aerr := make([dynamic]Snapshot, 0, filter.limit, allocator)
	if aerr != nil { return {}, .Out_Of_Memory }
	page = Page{items = items, allocator = allocator, bound_device = h.root_id.dev, bound_inode = h.root_id.ino}
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { break }
		if rc != SQLITE_ROW {
			destroy_page(&page)
			return {}, sql_error(rc)
		}
		snap, serr := row_snapshot(stmt, allocator)
		if serr != .None {
			destroy_page(&page)
			return {}, serr
		}
		append(&page.items, snap) // capacity was reserved for the whole limit
	}
	return page, .None
}
