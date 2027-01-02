#+build darwin
package eventstore

// The R5 local event ledger. One SQLite database under an explicit private
// directory keeps every accepted event, its immutable payload bytes, the
// per-source committed cursors and the receipts. Delivery publishes one framed
// file to the fixed private sink directory. All decisions come from
// odin/eventstore/policy. This file turns each verdict into one checked
// effect while holding the exclusive store lock.
//
// Layout of a store directory (mode 0700):
//   lock          advisory lock file
//   events.db     the ledger (mode 0600)
//   inbox/        envelope files supplied by the operator (mode 0700)
//   sink/         one token-named frame per published event (mode 0700)
//
// Assumes a cooperating local owner and a filesystem whose fsync and flock are
// honest. Nothing here is distributed or exactly-once across hosts.

import "base:runtime"
import "core:crypto"
import "core:crypto/sha2"
import "core:math/rand"
import "core:sys/posix"
import policy "./policy"

@(private)
DB_LEAF :: "events.db"
@(private)
ALLOWED_ENTRIES := [?]string{"lock", "events.db", "events.db-journal", "inbox", "sink"}

@(private)
Mode :: enum u8 {
	Read,
	Write,
	Init,
}

@(private)
Handle :: struct {
	root_fd:      i32,
	lock_fd:      i32,
	inbox_fd:     i32,
	sink_fd:      i32,
	root_id:      Identity,
	db_id:        Identity,
	root:         [PATH_MAX]u8,
	root_len:     int,
	db_path:      [PATH_MAX]u8,
	db:           rawptr,
	mode:         Mode,
	// Format, occurrence table and hook tables are tracked independently.
	format:       Format,
	routines:     bool,
	shape:        Shape,
	authority:    [16]u8,
	instance:     [ID_MAX]u8,
	instance_len: int,
	// Version 2 state. owner names this handle in the attempt history. store_id
	// binds frames to this store. init_bindings is borrowed during init.
	owner:         [16]u8,
	store_id:      [TOKEN_LEN]u8,
	init_bindings: []policy.Binding,
	// Only a fault build sets it: ROLLBACK then leaves the transaction open.
	commit_stuck:  bool,
	// The caller's budget for lock retries and validation.
	budget:        Budget,
}

@(private)
Row :: struct {
	found:       bool,
	row_id:      i64,
	position:    i64,
	generation:  i64,
	phase:       Phase,
	published:   bool,
	token:       [TOKEN_LEN]u8,
	binding_ok:  bool,
	payload_len: int,
	receipt:     i64,
	has_receipt: bool,
	// Version 2 columns. Zero for a version 1 row.
	revision:    i64,
	waiting:     bool,
	quarantined: bool,
	fault:       Error,
	sink:        policy.Sink,
}

@(private)
close_handle :: proc(h: ^Handle) {
	if h.db != nil {
		_ = sqlite3_close(h.db)
		h.db = nil
	}
	close_fd(&h.inbox_fd)
	close_fd(&h.sink_fd)
	close_fd(&h.lock_fd)
	close_fd(&h.root_fd)
}

// The root path must still name the pinned directory and the database name
// must still be the pinned file. Called immediately before each effect.
@(private)
root_bound :: proc(h: ^Handle) -> Error {
	return root_bound_leaf(h, DB_LEAF)
}

// Shared with the claim store, which pins its own database name.
@(private)
root_bound_leaf :: proc(h: ^Handle, db_leaf: string) -> Error {
	fd, id, res := walk_dir(string(h.root[:h.root_len]))
	switch res {
	case .Missing:
		return .Missing_Store
	case .Unsafe:
		return .Unsafe_Store
	case .Ok:
	}
	ev_close(fd)
	if id != h.root_id {
		return .Unsafe_Store
	}
	s: posix.stat_t
	l: Leaf
	if posix.fstatat(posix.FD(h.root_fd), leaf_of(&l, db_leaf), &s, {.SYMLINK_NOFOLLOW}) != .OK {
		return .Missing_Store
	}
	if (Identity{u64(s.st_dev), u64(s.st_ino)}) != h.db_id || s.st_nlink != 1 {
		return .Unsafe_Store
	}
	return .None
}

@(private)
open_private_dir :: proc(parent: i32, name: string) -> (fd: i32, err: Error) {
	l: Leaf
	fd = ev_openat(parent, leaf_of(&l, name), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if fd < 0 {
		if ev_errno()^ == ENOENT {
			return -1, .Missing_Store
		}
		return -1, .Unsafe_Store
	}
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || !dir_allowed(s, true) {
		ev_close(fd)
		return -1, .Unsafe_Store
	}
	return fd, .None
}

@(private)
open_handle :: proc(h: ^Handle, root, instance: string, mode: Mode, bindings: []policy.Binding = nil, budget := Budget{}) -> Error {
	h^ = {}
	h.budget = budget
	h.root_fd, h.lock_fd, h.inbox_fd, h.sink_fd = -1, -1, -1, -1
	h.mode = mode
	if !policy.valid_id(instance) {
		return .Invalid_Input
	}
	if bindings != nil {
		// Validated before anything is created.
		if mode != .Init || !policy.bindings_valid(bindings) {
			return .Invalid_Input
		}
		h.init_bindings = bindings
	}
	if mode == .Write {
		half := rand.uint64(crypto.random_generator())
		other := rand.uint64(crypto.random_generator())
		for i in 0 ..< 8 {
			h.owner[i] = u8(half >> (u64(i) * 8))
			h.owner[8 + i] = u8(other >> (u64(i) * 8))
		}
	}
	if !path_ok(root) {
		return .Unsafe_Store
	}
	fd, id, res := walk_dir(root)
	switch res {
	case .Missing:
		return .Missing_Store
	case .Unsafe:
		return .Unsafe_Store
	case .Ok:
	}
	h.root_fd, h.root_id = fd, id
	h.root_len = copy(h.root[:], root)
	e := open_handle_inner(h, instance)
	if e != .None {
		close_handle(h)
	}
	return e
}

@(private)
open_handle_inner :: proc(h: ^Handle, instance: string) -> Error {
	if h.mode == .Init {
		empty, listed := dir_clean(h.root_fd, nil)
		if !listed {
			return .Storage
		}
		if !empty {
			return .Unsafe_Store
		}
		fd, made := create_leaf(h.root_fd, "lock")
		if !made {
			return .Storage
		}
		h.lock_fd = fd
	} else {
		clean, listed := dir_clean(h.root_fd, ALLOWED_ENTRIES[:])
		if !listed {
			return .Storage
		}
		if !clean {
			return .Unsafe_Store
		}
		fd, errno := open_leaf(h.root_fd, "lock", O_RDWR)
		if fd < 0 {
			return .Missing_Store if errno == ENOENT else .Unsafe_Store
		}
		h.lock_fd = fd
		if _, _, fine := private_file_ok(fd); !fine {
			return .Unsafe_Store
		}
	}
	if e := lock_fd(h.lock_fd, h.mode != .Read, h.budget); e != .None {
		return e
	}
	if h.mode == .Init {
		for name in ([?]string{"inbox", "sink"}) {
			l: Leaf
			if ev_mkdirat(h.root_fd, leaf_of(&l, name), 0o700) != 0 {
				return .Storage
			}
			dfd, derr := open_private_dir_fix(h.root_fd, name)
			if derr != .None {
				return derr
			}
			if name == "inbox" {
				h.inbox_fd = dfd
			} else {
				h.sink_fd = dfd
			}
		}
	} else if h.mode == .Write {
		in_fd, ierr := open_private_dir(h.root_fd, "inbox")
		if ierr != .None {
			return ierr
		}
		h.inbox_fd = in_fd
		sink, serr := open_private_dir(h.root_fd, "sink")
		if serr != .None {
			return serr
		}
		h.sink_fd = sink
	}
	journal, jlisted := leaf_exists(h.root_fd, "events.db-journal")
	if !jlisted {
		return .Storage
	}
	if journal {
		// A leftover journal needs a writer to recover. A reader never repairs.
		if h.mode == .Read {
			return .Unsafe_Store
		}
		jfd, jerrno := open_leaf(h.root_fd, "events.db-journal", O_RDONLY)
		if jfd < 0 {
			return .Unsafe_Store if jerrno != ENOENT else .Storage
		}
		_, _, jfine := private_file_ok(jfd)
		ev_close(jfd)
		if !jfine {
			return .Unsafe_Store
		}
	}
	dbfd: i32
	if h.mode == .Init {
		created: bool
		dbfd, created = create_leaf(h.root_fd, DB_LEAF)
		if !created {
			return .Storage
		}
	} else {
		dberrno: i32
		dbfd, dberrno = open_leaf(h.root_fd, DB_LEAF, O_RDONLY)
		if dbfd < 0 {
			return .Missing_Store if dberrno == ENOENT else .Unsafe_Store
		}
	}
	size, dbid, dbfine := private_file_ok(dbfd)
	ev_close(dbfd)
	if !dbfine || (h.mode == .Init && size != 0) {
		return .Unsafe_Store
	}
	h.db_id = dbid
	n := copy(h.db_path[:PATH_MAX - 1], string(h.root[:h.root_len]))
	n += copy(h.db_path[n:PATH_MAX - 1], "/" + DB_LEAF)
	if n != h.root_len + 1 + len(DB_LEAF) {
		return .Unsafe_Store
	}
	db, serr := sql_open(cstring(&h.db_path[0]), h.mode == .Read)
	if serr != .None {
		return serr
	}
	h.db = db
	if e := root_bound(h); e != .None {
		return e
	}
	if h.mode == .Init {
		if len(h.init_bindings) > 0 {
			return init_schema_bound(h, instance)
		}
		return init_schema(h, instance)
	}
	// The stored version selects exactly one validator. There is no fallback.
	format, ferr := sql_format(h.db)
	if ferr != .None {
		return ferr
	}
	h.format = format
	len_: int
	verr: Error
	switch format {
	case .Legacy_V1:
		len_, h.shape, verr = sql_validate(h.db, h.instance[:], &h.authority, h.budget)
		if verr == .None {
			_, h.routines, verr = source_binding(h, "")
		}
	case .Bound_V2:
		len_, verr = sql_validate_bound(h.db, h.instance[:], &h.authority, h.budget)
		if verr == .None {
			h.shape, verr = sql_hook_shape(h.db)
		}
		h.store_id = derive_store_id(h.authority)
	}
	if verr != .None {
		return verr
	}
	h.instance_len = len_
	if string(h.instance[:h.instance_len]) != instance {
		return .Wrong_Instance
	}
	return .None
}

// SQLite rolls a synced journal back while a writer opens the store. It does not
// treat a journal that was never synced as hot and keeps the file, so every reader
// would go on refusing the store. One schema change that is rolled back makes
// SQLite delete the file. The database keeps its content. Only a writer whose
// caller holds the event's authority may call this: a refused caller writes nothing.
@(private)
retire_journal :: proc(h: ^Handle) -> Error {
	left, listed := leaf_exists(h.root_fd, "events.db-journal")
	if !listed {
		return .Storage
	}
	if !left {
		return .None
	}
	if e := begin(h); e != .None {
		return e
	}
	changed := sql_execute(h.db, "CREATE TABLE retired_journal(x INTEGER)")
	if sql_execute(h.db, "ROLLBACK") != .None {
		return .Storage
	}
	if changed != .None {
		return changed
	}
	remaining, checked := leaf_exists(h.root_fd, "events.db-journal")
	if !checked || remaining {
		return .Storage
	}
	return .None
}

// Creates a private directory leaf and forces its mode against the umask.
@(private)
open_private_dir_fix :: proc(parent: i32, name: string) -> (fd: i32, err: Error) {
	l: Leaf
	fd = ev_openat(parent, leaf_of(&l, name), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if fd < 0 {
		return -1, .Storage
	}
	if ev_fchmod(fd, 0o700) != 0 {
		ev_close(fd)
		return -1, .Storage
	}
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || !dir_allowed(s, true) {
		ev_close(fd)
		return -1, .Unsafe_Store
	}
	return fd, .None
}

@(private)
init_schema :: proc(h: ^Handle, instance: string) -> Error {
	if e := sql_execute(h.db, "BEGIN IMMEDIATE"); e != .None {
		return e
	}
	done := false
	defer if !done {
		_ = sql_execute(h.db, "ROLLBACK")
	}
	for statement in SCHEMA {
		if e := sql_execute(h.db, statement); e != .None {
			return e
		}
	}
	half := rand.uint64(crypto.random_generator())
	other := rand.uint64(crypto.random_generator())
	for i in 0 ..< 8 {
		h.authority[i] = u8(half >> (u64(i) * 8))
		h.authority[8 + i] = u8(other >> (u64(i) * 8))
	}
	args := []Arg{h.authority[:], instance}
	if e := sql_write(h.db, "INSERT INTO meta(singleton,authority,instance,version,next_row,next_generation) VALUES(1,?1,?2,1,1,1)", args, 1); e != .None {
		return e
	}
	if e := sql_execute(h.db, "PRAGMA application_id=1313555798"); e != .None {
		return e
	}
	scratch: [ID_MAX]u8
	auth: [16]u8
	if _, _, e := sql_validate(h.db, scratch[:], &auth); e != .None {
		return e
	}
	if e := sql_execute(h.db, "COMMIT"); e != .None {
		return e
	}
	done = true
	copy(h.instance[:], instance)
	h.instance_len = len(instance)
	return .None
}

// Creates the ledger in an empty private directory prepared by the caller and
// binds the instance permanently.
store_init :: proc(root, instance: string) -> Error {
	h: Handle
	if e := open_handle(&h, root, instance, .Init); e != .None {
		return e
	}
	close_handle(&h)
	return .None
}

// Whether an occurrence routine or a hook registration owns a source.
@(private)
extension_owner :: proc(h: ^Handle, source: string) -> (routine, hook: bool, err: Error) {
	if h.routines {
		routine, _, err = source_binding(h, source)
		if err != .None {
			return false, false, err
		}
	}
	if h.shape == .Hook {
		hook, err = count_where(h, "SELECT count(*) FROM hook_sources WHERE source=?1", []Arg{source})
		if err != .None {
			return false, false, err
		}
	}
	return routine, hook, .None
}

// The load used outside this file. An open transaction there is always the
// occurrence ledger load, which only a version 1 store admits and never for a
// hook owned source. Outside a transaction it serves the bound operations and
// the recheck after a rolled back commit. This file uses load_event directly.
@(private)
load_row :: proc(h: ^Handle, source, event: string, row: ^Row, payload: []u8) -> Error {
	if sqlite3_get_autocommit(h.db) == 0 {
		row^ = {}
		if h.format != .Legacy_V1 {
			return .Unsupported
		}
		_, hook, e := extension_owner(h, source)
		if e != .None {
			return e
		}
		if hook {
			return .Conflict
		}
	}
	return load_event(h, source, event, row, payload)
}

@(private)
load_event :: proc(h: ^Handle, source, event: string, row: ^Row, payload: []u8) -> Error {
	if h.format == .Bound_V2 {
		return load_bound_row(h, source, event, row, payload)
	}
	row^ = {}
	stmt, perr := sql_prepare(
		h.db,
		"SELECT row_id, position, phase, published, generation, token, payload, binding, (SELECT receipt_id FROM receipts r WHERE r.row_id=events.row_id) FROM events WHERE source=?1 AND event_id=?2",
	)
	if perr != .None {
		return perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{source, event}); e != .None {
		return e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	if rc != SQLITE_ROW {
		return sql_error(rc)
	}
	for c in i32(0) ..< 5 {
		if !column_is_int(stmt, c) {
			return .Corrupt
		}
	}
	phase_raw := sqlite3_column_int64(stmt, 2)
	published := sqlite3_column_int64(stmt, 3)
	if phase_raw < 0 || phase_raw > 3 || published < 0 || published > 1 {
		return .Corrupt
	}
	row.row_id = sqlite3_column_int64(stmt, 0)
	row.position = sqlite3_column_int64(stmt, 1)
	row.phase = Phase(phase_raw)
	row.published = published == 1
	row.generation = sqlite3_column_int64(stmt, 4)
	tn, tok := column_text(stmt, 5, row.token[:])
	if !tok || tn != TOKEN_LEN || !policy.valid_token(string(row.token[:])) {
		return .Corrupt
	}
	pn, pok := column_blob(stmt, 6, payload)
	if !pok {
		return .Corrupt
	}
	row.payload_len = pn
	binding: [32]u8
	bn, bok := column_text(stmt, 7, binding[:])
	row.binding_ok = bok && string(binding[:bn]) == SINK_BINDING
	if column_is_int(stmt, 8) {
		row.receipt = sqlite3_column_int64(stmt, 8)
		row.has_receipt = true
	} else if sqlite3_column_type(stmt, 8) != SQLITE_NULL_TYPE {
		return .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	row.found = true
	return .None
}

@(private)
SQLITE_NULL_TYPE :: 5

@(private)
source_cursor :: proc(h: ^Handle, source: string) -> (i64, Error) {
	v, _, e := sql_int(h.db, "SELECT cursor FROM sources WHERE source=?1", []Arg{source})
	return v, e
}

@(private)
count_where :: proc(h: ^Handle, sql: cstring, args: []Arg) -> (bool, Error) {
	v, _, e := sql_int(h.db, sql, args)
	return v > 0, e
}

// Copies the row and the committed cursor into an owned snapshot.
@(private)
fill :: proc(h: ^Handle, s: ^Snapshot, ident: Ident, row: ^Row, payload: []u8, duplicate: bool, allocator: runtime.Allocator) -> Error {
	cur, cerr := source_cursor(h, ident.source)
	if cerr != .None {
		return cerr
	}
	if e := snapshot_build(s, ident, string(row.token[:]), payload[:row.payload_len], allocator); e != .None {
		return e
	}
	s.found = true
	s.duplicate = duplicate
	s.position = row.position
	s.committed = cur
	s.phase = row.phase
	s.published = row.published
	s.receipt = row.receipt
	s.has_receipt = row.has_receipt
	if h.format == .Bound_V2 {
		if e := fill_bound(h, s, row); e != .None {
			snapshot_destroy(s)
			return e
		}
	}
	return .None
}

// Fill for error returns. A failed copy leaves an empty snapshot and keeps the
// original error.
@(private)
fill_keep :: proc(h: ^Handle, s: ^Snapshot, ident: Ident, row: ^Row, payload: []u8, allocator: runtime.Allocator) {
	_ = fill(h, s, ident, row, payload, false, allocator)
}

@(private)
derive_token :: proc(authority: [16]u8, row_id: i64, ident: Ident, position: i64) -> [TOKEN_LEN]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko-event-token-1"))
	auth := authority
	sha2.update(&ctx, auth[:])
	words := [2]u64{u64(row_id), u64(position)}
	for w in words {
		b: [8]u8
		for i in 0 ..< 8 {
			b[i] = u8(w >> (u64(i) * 8))
		}
		sha2.update(&ctx, b[:])
	}
	for text in ([3]string{ident.instance, ident.source, ident.event}) {
		sha2.update(&ctx, []u8{u8(len(text))})
		sha2.update(&ctx, transmute([]u8)text)
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	out: [TOKEN_LEN]u8
	for i in 0 ..< 16 {
		out[2 * i] = hex[digest[i] >> 4]
		out[2 * i + 1] = hex[digest[i] & 15]
	}
	return out
}

@(private)
read_inbox :: proc(h: ^Handle, file: string, buf: []u8) -> (int, Error) {
	fd, _ := open_leaf(h.inbox_fd, file, O_RDONLY)
	if fd < 0 {
		return 0, .Bad_Envelope
	}
	defer ev_close(fd)
	size, _, fine := private_file_ok(fd)
	if !fine || size > i64(len(buf)) {
		return 0, .Bad_Envelope
	}
	n, too_big, read_ok := read_all(fd, buf)
	if !read_ok || too_big || i64(n) != size {
		return 0, .Bad_Envelope
	}
	return n, .None
}

@(private)
begin :: proc(h: ^Handle) -> Error {
	return sql_execute(h.db, "BEGIN IMMEDIATE")
}

@(private)
rollback :: proc(h: ^Handle) {
	when EVENTSTORE_FAULTS {
		if h.commit_stuck {
			return
		}
	}
	_ = sql_execute(h.db, "ROLLBACK")
}

// A COMMIT whose outcome the caller inspects when it fails. A fault build can
// fail it at point, leaving the transaction open or after it became durable.
@(private)
commit :: proc(h: ^Handle, point: string) -> Error {
	when EVENTSTORE_FAULTS {
		switch commit_fault(point) {
		case .Stuck:
			h.commit_stuck = true
			return .Storage
		case .Lost:
			_ = sql_execute(h.db, "COMMIT")
			return .Storage
		case .None:
		}
	}
	return sql_execute(h.db, "COMMIT")
}

// While a transaction is open a read sees this connection's own pending
// writes, so it is no evidence of anything durable.
@(private)
transaction_open :: proc(h: ^Handle) -> bool {
	return sqlite3_get_autocommit(h.db) == 0
}

// Ends a transaction whose COMMIT failed. Only after true may the handle be
// asked what became of it. On false the caller reports the failure and stops;
// closing the handle discards the writes.
@(private)
commit_ended :: proc(h: ^Handle) -> bool {
	rollback(h)
	return !transaction_open(h)
}

// Receives one envelope from the private inbox. Exact duplicates return the
// stored result with duplicate set and no new claim.
receive :: proc(root: string, req: Receive_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !policy.valid_id(req.source) || !policy.valid_id(req.event) || !policy.valid_id(req.instance) || !policy.valid_id(req.file) || req.position <= 0 {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)

	data: [policy.ENVELOPE_MAX]u8
	n, rerr := read_inbox(&h, req.file, data[:])
	if rerr != .None {
		return {}, rerr
	}
	env, perr := policy.parse_envelope(data[:n])
	if perr != .None {
		return {}, .Bad_Envelope
	}
	if env.instance != req.instance || env.source != req.source || env.event != req.event || env.position != req.position {
		return {}, .Envelope_Mismatch
	}
	// A source owned by a routine or a hook takes no ordinary receive, not even
	// a duplicate. Checked under the store lock before either format proceeds.
	routine, hook, xerr := extension_owner(&h, req.source)
	if xerr != .None {
		return {}, xerr
	}
	if routine || hook {
		return {}, .Conflict
	}
	if h.format == .Bound_V2 {
		return receive_bound(&h, req, env, allocator)
	}

	if e := begin(&h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(&h)
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_event(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	cursor, cerr := source_cursor(&h, req.source)
	if cerr != .None {
		return {}, cerr
	}
	facts := policy.Receive_Facts {
		cursor    = cursor,
		key_found = row.found,
	}
	if row.found {
		facts.key_same = row.position == req.position && row.binding_ok && string(stored[:row.payload_len]) == string(env.payload)
	} else {
		held, herr := count_where(&h, "SELECT count(*) FROM events WHERE source=?1 AND position=?2", []Arg{req.source, req.position})
		if herr != .None {
			return {}, herr
		}
		facts.position_held = held
	}
	open_rows, oerr := count_where(&h, "SELECT count(*) FROM events WHERE source=?1 AND phase<3", []Arg{req.source})
	if oerr != .None {
		return {}, oerr
	}
	facts.unsettled = open_rows

	switch policy.receive_decide(req.position, facts) {
	case .Invalid:
		return {}, .Invalid_Input
	case .Conflict:
		return {}, .Conflict
	case .Overlap:
		return {}, .Overlap
	case .Gap:
		return {}, .Gap
	case .Exhausted:
		return {}, .Exhausted
	case .Duplicate:
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Accept:
	}

	if fault("receive-write") {
		return {}, .Full
	}
	next, found, nerr := sql_int(h.db, "SELECT next_row FROM meta WHERE singleton=1", nil)
	if nerr != .None || !found || next < 1 || next == max(i64) {
		return {}, .Corrupt if nerr == .None else nerr
	}
	if e := sql_write(h.db, "UPDATE meta SET next_row=?1 WHERE singleton=1 AND next_row=?2", []Arg{next + 1, next}, 1); e != .None {
		return {}, e
	}
	has_source, serr := count_where(&h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{req.source})
	if serr != .None {
		return {}, serr
	}
	if !has_source {
		if e := sql_write(h.db, "INSERT INTO sources(source,cursor) VALUES(?1,0)", []Arg{req.source}, 1); e != .None {
			return {}, e
		}
	}
	token := derive_token(h.authority, next, req.ident, req.position)
	insert := []Arg{next, req.source, req.event, req.position, env.payload, SINK_BINDING, string(token[:])}
	if e := sql_write(
		h.db,
		"INSERT INTO events(row_id,source,event_id,position,payload,binding,token,phase,published,generation) VALUES(?1,?2,?3,?4,?5,?6,?7,0,0,0)",
		insert,
		1,
	); e != .None {
		return {}, e
	}
	if e := commit(&h, "commit-receive"); e != .None {
		// An ambiguous outcome is inspected before anything is reported.
		finished = true
		if !commit_ended(&h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_event(&h, req.source, req.event, &check, scratch[:]) != .None || !check.found || check.position != req.position || string(scratch[:check.payload_len]) != string(env.payload) {
			return {}, e
		}
		row = check
		copy(stored[:], scratch[:check.payload_len])
	} else {
		finished = true
		row = Row {
			found       = true,
			row_id      = next,
			position    = req.position,
			phase       = .Pending,
			token       = token,
			binding_ok  = true,
			payload_len = len(env.payload),
		}
		copy(stored[:], env.payload)
	}
	_ = fault("receive-committed")
	if e := fill(&h, &snap, req.ident, &row, stored[:], false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

// Returns the stored envelope, phase, token, committed cursor and receipt.
// Read only: no inbox read, no dispatch, no repair, no write.
replay :: proc(root: string, ident: Ident, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !policy.valid_id(ident.source) || !policy.valid_id(ident.event) || !policy.valid_id(ident.instance) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, ident.instance, .Read); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_event(&h, ident.source, ident.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	if e := fill(&h, &snap, ident, &row, stored[:], false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

@(private)
check_authority :: proc(row: ^Row, req: Authority_Request) -> (ok: bool, why: Error) {
	if row.position != req.position {
		return false, .Wrong_Cursor
	}
	if string(row.token[:]) != req.token {
		return false, .Wrong_Token
	}
	return true, .None
}

@(private)
authority_valid :: proc(req: Authority_Request) -> bool {
	return policy.valid_id(req.source) && policy.valid_id(req.event) && policy.valid_id(req.instance) && req.position > 0 && policy.valid_token(req.token)
}

@(private)
frame_of :: proc(ident: Ident, row: ^Row, payload: []u8, out: []u8) -> (int, bool) {
	return policy.frame_write(
		out,
		policy.Frame_Fields {
			token = string(row.token[:]),
			instance = ident.instance,
			source = ident.source,
			event = ident.event,
			position = row.position,
			payload = payload[:row.payload_len],
		},
	)
}

// Publishes one frame to the token-named leaf without replacing anything.
@(private)
publish :: proc(h: ^Handle, token: string, frame: []u8) -> policy.Attempt {
	stage_buf: [TOKEN_LEN + 8]u8
	n := copy(stage_buf[:], ".stage-")
	n += copy(stage_buf[n:], token)
	stage := string(stage_buf[:n])
	if cancel_requested() {
		return .Interrupted
	}
	if root_bound(h) != .None {
		return .Failed
	}
	fd, made := create_leaf(h.sink_fd, stage)
	if !made {
		return .Failed
	}
	staged := write_all(fd, frame) && sync_fd(fd)
	ev_close(fd)
	stage_leaf: Leaf
	if !staged || fault("stage-written") {
		_ = ev_unlinkat(h.sink_fd, leaf_of(&stage_leaf, stage), 0)
		return .Failed
	}
	if cancel_requested() {
		_ = ev_unlinkat(h.sink_fd, leaf_of(&stage_leaf, stage), 0)
		return .Interrupted
	}
	final_leaf: Leaf
	if ev_linkat(h.sink_fd, leaf_of(&stage_leaf, stage), h.sink_fd, leaf_of(&final_leaf, token), 0) != 0 {
		_ = ev_unlinkat(h.sink_fd, leaf_of(&stage_leaf, stage), 0)
		return .Failed
	}
	_ = fault("publish-linked")
	_ = ev_unlinkat(h.sink_fd, leaf_of(&stage_leaf, stage), 0)
	if !sync_fd(h.sink_fd) {
		return .Failed
	}
	_ = fault("publish-synced")
	return .Published
}

// The exact durable evidence of the final leaf. A leaf that still has its
// staging twin is repaired as for a bound sink: only after the twin is the same
// inode and the whole frame is private and equal. Anything else that exists is
// left as it is and is not evidence.
@(private)
verify_sink :: proc(h: ^Handle, token: string, frame: []u8) -> policy.Evidence {
	seen := inspect_sink(h.sink_fd, token, frame, true)
	if seen.known {
		return seen.evidence
	}
	// Verified but unknown is a failed removal or sync, to be tried again.
	if seen.evidence == .Verified || probe_leaf(h.sink_fd, token) == .Absent {
		return .Missing
	}
	return .Mismatch
}

// Publishes the frame of a pending event once and records the outcome. Only the
// original live owner holds the store lock for this whole span.
deliver :: proc(root: string, req: Authority_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !authority_valid(req) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.format != .Legacy_V1 {
		// A bound store needs the revision and sink of deliver_bound.
		return {}, .Unsupported
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_event(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req)
	if authorized {
		if e := retire_journal(&h); e != .None {
			return {}, e
		}
	}
	verdict := policy.deliver_decide(
		policy.Deliver_Facts{phase = row.phase, published = row.published, authorized = authorized, cancelled = cancel_requested()},
	)
	switch verdict {
	case .Refuse:
		return {}, why
	case .Cancel:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Cancelled
	case .Confirmed, .Awaiting_Ack:
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Blocked:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Uncertain
	case .Mark_Uncertain:
		// The owner is gone and nothing proves publication. Never publish again.
		args := []Arg{row.row_id, row.generation}
		if e := sql_write(h.db, "UPDATE events SET phase=2 WHERE row_id=?1 AND phase=1 AND published=0 AND generation=?2", args, 1); e != .None {
			return {}, e
		}
		row.phase = .Uncertain
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Uncertain
	case .Issue:
		return issue_and_publish(&h, req.ident, &row, stored[:], allocator)
	}
	return {}, .Corrupt
}

@(private)
issue_and_publish :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	if fault("issue-before") {
		return {}, .Full
	}
	if cancel_requested() {
		fill_keep(h, &snap, ident, row, payload, allocator)
		return snap, .Cancelled
	}
	if e := root_bound(h); e != .None {
		return {}, e
	}
	generation, found, gerr := sql_int(h.db, "SELECT next_generation FROM meta WHERE singleton=1", nil)
	if gerr != .None || !found || generation < 1 || generation == max(i64) {
		return {}, .Corrupt if gerr == .None else gerr
	}
	if e := begin(h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	if e := sql_write(h.db, "UPDATE meta SET next_generation=?1 WHERE singleton=1 AND next_generation=?2", []Arg{generation + 1, generation}, 1); e != .None {
		return {}, e
	}
	if e := sql_write(h.db, "UPDATE events SET phase=1, generation=?1 WHERE row_id=?2 AND phase=0", []Arg{generation, row.row_id}, 1); e != .None {
		return {}, e
	}
	if fault("issue-write") {
		return {}, .Full
	}
	if e := commit(h, "commit-issue"); e != .None {
		finished = true
		if !commit_ended(h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_event(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.phase != .Issued || check.generation != generation {
			return {}, e
		}
	}
	finished = true
	row.phase = .Issued
	row.generation = generation
	_ = fault("issue-committed")

	frame: [policy.FRAME_MAX]u8
	n, framed := frame_of(ident, row, payload, frame[:])
	attempt: policy.Attempt = .Failed
	if framed {
		attempt = publish(h, string(row.token[:]), frame[:n])
	}
	switch policy.settle_attempt(attempt) {
	case .Keep_Issued_Published:
		if fault("mark-before") {
			fill_keep(h, &snap, ident, row, payload, allocator)
			return snap, .Uncertain
		}
		if e := sql_write(h.db, "UPDATE events SET published=1 WHERE row_id=?1 AND phase=1 AND generation=?2", []Arg{row.row_id, generation}, 1); e != .None {
			fill_keep(h, &snap, ident, row, payload, allocator)
			return snap, .Uncertain
		}
		row.published = true
		if e := fill(h, &snap, ident, row, payload, false, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Mark_Uncertain:
		_ = sql_write(h.db, "UPDATE events SET phase=2 WHERE row_id=?1 AND phase=1 AND generation=?2", []Arg{row.row_id, generation}, 1)
		row.phase = .Uncertain
		fill_keep(h, &snap, ident, row, payload, allocator)
		return snap, .Uncertain
	}
	return {}, .Corrupt
}

// Acknowledges one published event. Requires verified durable sink evidence.
ack :: proc(root: string, req: Authority_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !authority_valid(req) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.format != .Legacy_V1 {
		return {}, .Unsupported
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_event(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req)
	if authorized {
		if e := retire_journal(&h); e != .None {
			return {}, e
		}
	}
	cursor, cerr := source_cursor(&h, req.source)
	if cerr != .None {
		return {}, cerr
	}
	evidence: policy.Evidence = .Missing
	if authorized && (row.phase == .Issued || row.phase == .Uncertain) {
		frame: [policy.FRAME_MAX]u8
		n, framed := frame_of(req.ident, &row, stored[:], frame[:])
		if !framed {
			return {}, .Corrupt
		}
		evidence = verify_sink(&h, string(row.token[:]), frame[:n])
		_ = fault("ack-verified")
	}
	verdict := policy.ack_decide(
		policy.Ack_Facts {
			phase = row.phase,
			authorized = authorized,
			evidence = evidence,
			cursor = cursor,
			position = row.position,
			cancelled = cancel_requested(),
		},
	)
	switch verdict {
	case .Refuse:
		return {}, why
	case .Not_Pending:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Not_Pending
	case .Missing:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Evidence_Missing
	case .Mismatch:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Evidence_Mismatch
	case .Cancel:
		fill_keep(&h, &snap, req.ident, &row, stored[:], allocator)
		return snap, .Cancelled
	case .Conflict:
		return {}, .Conflict
	case .Already:
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Confirm:
		return confirm(&h, req.ident, &row, cursor, stored[:], allocator)
	}
	return {}, .Corrupt
}

@(private)
confirm :: proc(h: ^Handle, ident: Ident, row: ^Row, cursor: i64, payload: []u8, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	next, advanced := policy.next_cursor(cursor, row.position)
	if !advanced {
		return {}, .Conflict
	}
	if e := root_bound(h); e != .None {
		return {}, e
	}
	if e := begin(h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	if e := sql_write(h.db, "INSERT INTO receipts(row_id) VALUES(?1)", []Arg{row.row_id}, 1); e != .None {
		return {}, e
	}
	if e := sql_write(h.db, "UPDATE events SET phase=3, published=1 WHERE row_id=?1 AND phase IN (1,2)", []Arg{row.row_id}, 1); e != .None {
		return {}, e
	}
	if e := sql_write(h.db, "UPDATE sources SET cursor=?1 WHERE source=?2 AND cursor=?3", []Arg{next, ident.source, cursor}, 1); e != .None {
		return {}, e
	}
	if fault("ack-write") {
		return {}, .Full
	}
	if e := commit(h, "commit-ack"); e != .None {
		finished = true
		if !commit_ended(h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_event(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.phase != .Confirmed {
			return {}, e
		}
	}
	finished = true
	_ = fault("ack-committed")
	again: Row
	if e := load_event(h, ident.source, ident.event, &again, payload); e != .None || !again.found || again.phase != .Confirmed || !again.has_receipt {
		return {}, .Corrupt
	}
	if e := fill(h, &snap, ident, &again, payload, false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

// Explicit reconciliation of an uncertain event. Stores created by `init`
// are version 1. They keep no durable pre-effect attempt record, so no retry
// can be proved safe and every request is refused as unsupported. Nothing is
// written, sent, confirmed or advanced here. Authority and the sink binding
// are checked first so the refusal never reveals state to a caller without the
// token.
reconcile :: proc(root: string, req: Reconcile_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !authority_valid(req.auth) || req.revision <= 0 || !policy.valid_id(req.sink) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Read); e != .None {
		return {}, e
	}
	if h.format == .Bound_V2 {
		// A bound store reconciles under the exclusive writer lock.
		close_handle(&h)
		return reconcile_bound(root, req, allocator)
	}
	defer close_handle(&h)
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_event(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req.auth)
	verdict := policy.reconcile_decide(
		req.action,
		policy.Reconcile_Facts{format = .Legacy_V1, phase = row.phase, authorized = authorized, revision_ok = true, sink_ok = req.sink == SINK_BINDING},
	)
	#partial switch verdict {
	case .Refuse:
		return {}, why
	case .Unsupported:
		return {}, .Unsupported
	}
	return {}, .Corrupt
}
