#+build darwin
package instruction_store

// The caller pins a private 0700 host directory, holds its exclusive lock and
// passes both the descriptor and the path that was walked to reach it. No
// transaction outlives one call, so no computation runs inside one.

import instruction ".."
import "core:sys/posix"

foreign import instruction_libc "system:c"

@(default_calling_convention = "c")
foreign instruction_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
ENOENT :: 2

Store :: struct {
	db:      rawptr,
	options: Options,
}

@(private)
file_private :: proc(dir_fd: i32, create: bool) -> Error {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir_fd), FILE_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if sys_errno()^ != ENOENT {return .Unsafe}
		if !create {return .Missing}
		made := posix.openat(posix.FD(dir_fd), FILE_NAME, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if i32(made) < 0 {return .Write_Failed}
		posix.close(made)
		if posix.fsync(posix.FD(dir_fd)) != .OK {return .Write_Failed}
		if posix.fstatat(posix.FD(dir_fd), FILE_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {return .Unsafe}
	}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode != 0o100600 || u64(st.st_nlink) != 1 || u32(st.st_uid) != u32(posix.geteuid()) {return .Unsafe}
	fd := posix.openat(posix.FD(dir_fd), FILE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if i32(fd) < 0 {return .Unsafe}
	defer posix.close(fd)
	acl := sys_acl_get(i32(fd), 0x100)
	if acl != nil {
		sys_acl_free(acl)
		return .Unsafe
	}
	return sys_errno()^ == ENOENT ? Error.None : Error.Unsafe
}

// Open the inbox of a host directory. Without create a missing or empty
// database is Missing and no schema is written.
open :: proc(dir_fd: i32, dir_path: string, create: bool, options := Options{}) -> (s: Store, why: Error) {
	if why = file_private(dir_fd, create); why != .None {return}
	path: [1024]u8
	name := "/" + FILE_NAME
	if len(dir_path) + len(name) >= len(path) {return {}, .Invalid}
	n := copy(path[:], dir_path)
	copy(path[n:], name)
	db: rawptr
	rc := sqlite3_open_v2(cstring(&path[0]), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
	if rc != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		why = sql_error(rc)
		if why == .None {why = .Write_Failed}
		return {}, why
	}
	// A busy lock is reported at once. The caller decides about a retry.
	_ = sqlite3_busy_timeout(db, 0)
	_ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 16384)
	why = run(db, "PRAGMA journal_mode=DELETE")
	if why == .None {why = run(db, "PRAGMA synchronous=FULL")}
	if why == .None {why = run(db, "PRAGMA fullfsync=1")}
	if why == .None {why = schema(db, create)}
	if why != .None {
		_ = sqlite3_close(db)
		return {}, why
	}
	return Store{db = db, options = options}, .None
}

close :: proc(s: ^Store) {
	if s != nil && s.db != nil {
		_ = sqlite3_close(s.db)
		s.db = nil
	}
}

@(private)
rollback :: proc(db: rawptr, why: Error) -> Error {
	_ = run(db, "ROLLBACK")
	return why
}

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (u64, Error) {
	stmt, err := prep(db, sql)
	if err != .None {return 0, err}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {return 0, sql_error(rc) == .None ? Error.Corrupt : sql_error(rc)}
	v, ok := col_u64(stmt, 0)
	if !ok {return 0, .Corrupt}
	return v, .None
}

@(private)
schema :: proc(db: rawptr, create: bool) -> Error {
	if why := run(db, "BEGIN IMMEDIATE"); why != .None {return why}
	tables, why := scalar(db, "SELECT count(*) FROM sqlite_master")
	if why != .None {return rollback(db, why)}
	if tables == 0 {
		if !create {return rollback(db, .Missing)}
		ddl := [?]cstring {
			"CREATE TABLE meta(id INTEGER PRIMARY KEY CHECK(id=1), version INTEGER NOT NULL)",
			"CREATE TABLE intake(drone BLOB PRIMARY KEY CHECK(length(drone)=16), run_key BLOB NOT NULL UNIQUE CHECK(length(run_key)=32), binding BLOB NOT NULL CHECK(length(binding)=32), board_device INTEGER NOT NULL, board_inode INTEGER NOT NULL, task INTEGER NOT NULL, generation INTEGER NOT NULL, attempt INTEGER NOT NULL, epoch INTEGER NOT NULL, topic BLOB NOT NULL, input BLOB NOT NULL CHECK(length(input) BETWEEN 1 AND 4096), UNIQUE(board_device, board_inode, task, attempt, epoch))",
			"CREATE TABLE edge(drone BLOB NOT NULL, position INTEGER NOT NULL CHECK(position BETWEEN 0 AND 7), pred BLOB NOT NULL CHECK(length(pred)=16 AND pred<>drone), PRIMARY KEY(drone, position), UNIQUE(drone, pred))",
			"CREATE TABLE receipt(drone BLOB PRIMARY KEY CHECK(length(drone)=16), state INTEGER NOT NULL CHECK(state BETWEEN 1 AND 7), owner INTEGER NOT NULL, fence INTEGER NOT NULL, last_time INTEGER NOT NULL, evidence BLOB NOT NULL CHECK(length(evidence)=32), digest BLOB NOT NULL CHECK(length(digest)=32), CHECK(state<>4 OR evidence<>zeroblob(32)))",
			"INSERT INTO meta VALUES(1,1)",
		}
		for sql in ddl {
			if e := run(db, sql); e != .None {return rollback(db, e)}
		}
	} else {
		version, verr := scalar(db, "SELECT version FROM meta WHERE id=1")
		if verr != .None {return rollback(db, verr)}
		if version != SCHEMA_VERSION {return rollback(db, .Version)}
	}
	if e := run(db, "COMMIT"); e != .None {return rollback(db, e)}
	return .None
}

// True when the boundary is the injected one. With die the process ends here.
@(private)
cut_here :: proc(s: ^Store, at: Cut) -> bool {
	if s.options.cut != at {return false}
	if s.options.die {posix._exit(87)}
	return true
}

// A validated copy of one request with its receipt and ordered edges.
get :: proc(s: ^Store, drone: instruction.ID) -> (r: Record, why: Error) {
	key := drone
	stmt, err := prep(s.db, "SELECT i.run_key, i.binding, i.task, i.generation, i.attempt, i.epoch, i.topic, i.input, r.state, r.owner, r.fence, r.last_time, r.evidence, r.digest FROM intake i LEFT JOIN receipt r ON r.drone=i.drone WHERE i.drone=?")
	if err != .None {return {}, err}
	defer _ = sqlite3_finalize(stmt)
	if err = bind(stmt, {key[:]}); err != .None {return {}, err}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, .Missing}
	if rc != SQLITE_ROW {return {}, sql_error(rc)}
	r.drone = drone
	run_n, o1 := col_blob(stmt, 0, r.run_key[:])
	binding_n, o2 := col_blob(stmt, 1, r.binding[:])
	task, o3 := col_u64(stmt, 2)
	generation, o4 := col_u64(stmt, 3)
	attempt, o5 := col_u64(stmt, 4)
	epoch, o6 := col_u64(stmt, 5)
	topic_n, o7 := col_blob(stmt, 6, r.topic_bytes[:])
	text_n, o8 := col_blob(stmt, 7, r.text_bytes[:])
	state, o9 := col_u64(stmt, 8)
	owner, o10 := col_u64(stmt, 9)
	fence, o11 := col_u64(stmt, 10)
	last, o12 := col_u64(stmt, 11)
	evidence_n, o13 := col_blob(stmt, 12, r.evidence[:])
	digest_n, o14 := col_blob(stmt, 13, r.digest[:])
	if !(o1 && o2 && o3 && o4 && o5 && o6 && o7 && o8 && o9 && o10 && o11 && o12 && o13 && o14) {return {}, .Corrupt}
	if run_n != 32 || binding_n != 32 || evidence_n != 32 || digest_n != 32 || text_n < 1 || topic_n < 1 {return {}, .Corrupt}
	if state < u64(instruction.State.Pending) || state > u64(instruction.State.Cancelled) {return {}, .Corrupt}
	if state == u64(instruction.State.Completed) && r.evidence == (instruction.Digest{}) {return {}, .Corrupt}
	r.task, r.generation, r.attempt, r.epoch = task, generation, attempt, epoch
	r.topic_n, r.text_n = topic_n, text_n
	r.row = instruction.Row{state = instruction.State(state), owner = owner, fence = fence, last_time = last}

	edges, eerr := prep(s.db, "SELECT position, pred FROM edge WHERE drone=? ORDER BY position")
	if eerr != .None {return {}, eerr}
	defer _ = sqlite3_finalize(edges)
	if eerr = bind(edges, {key[:]}); eerr != .None {return {}, eerr}
	for {
		rc = sqlite3_step(edges)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {return {}, sql_error(rc)}
		position, ok := col_u64(edges, 0)
		if !ok || position != u64(r.after_count) || r.after_count >= instruction.MAX_AFTER {return {}, .Corrupt}
		n, got := col_blob(edges, 1, r.after[r.after_count][:])
		if !got || n != 16 {return {}, .Corrupt}
		r.after_count += 1
	}
	return r, .None
}

// The drone already recorded for one signed Run identity.
find_run :: proc(s: ^Store, run_key: instruction.Digest) -> (drone: instruction.ID, found: bool, why: Error) {
	key := run_key
	stmt, err := prep(s.db, "SELECT drone FROM intake WHERE run_key=?")
	if err != .None {return {}, false, err}
	defer _ = sqlite3_finalize(stmt)
	if err = bind(stmt, {key[:]}); err != .None {return {}, false, err}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, false, .None}
	if rc != SQLITE_ROW {return {}, false, sql_error(rc)}
	n, ok := col_blob(stmt, 0, drone[:])
	if !ok || n != 16 {return {}, false, .Corrupt}
	return drone, true, .None
}

// Insert the immutable request, its Run key, ordered edges, task binding and
// Pending receipt in one transaction. A lost acknowledgement is Indeterminate
// and the caller reopens and reconciles.
intake :: proc(s: ^Store, record: ^Record, board_device, board_inode, now: u64) -> Error {
	db := s.db
	next_row, decision := instruction.step(instruction.Row{}, instruction.Event{op = .Intake, facts = {now = now}})
	if decision != .None {return .Invalid}
	if why := run(db, "BEGIN IMMEDIATE"); why != .None {return why}
	zero: instruction.Digest
	why := exec(db, "INSERT INTO intake VALUES(?,?,?,?,?,?,?,?,?,?,?)", {
		record.drone[:], record.run_key[:], record.binding[:], i64(board_device), i64(board_inode),
		i64(record.task), i64(record.generation), i64(record.attempt), i64(record.epoch),
		record.topic_bytes[:record.topic_n], record.text_bytes[:record.text_n],
	})
	if why != .None {return rollback(db, why)}
	if cut_here(s, .Intake_Request) {return rollback(db, .Write_Failed)}
	for i in 0 ..< record.after_count {
		why = exec(db, "INSERT INTO edge VALUES(?,?,?)", {record.drone[:], i64(i), record.after[i][:]})
		if why != .None {return rollback(db, why)}
	}
	why = exec(db, "INSERT INTO receipt VALUES(?,?,0,0,?,?,?)", {record.drone[:], i64(next_row.state), i64(next_row.last_time), zero[:], zero[:]})
	if why != .None {return rollback(db, why)}
	if cut_here(s, .Intake_Edges) {return rollback(db, .Write_Failed)}
	if e := run(db, "COMMIT"); e != .None {return rollback(db, .Indeterminate)}
	if cut_here(s, .Intake_Committed) {return .Indeterminate}
	return .None
}

// Decide one row transition with instruction.step and write it by a
// conditional update that must change exactly one row. A refusal writes
// nothing. Evidence and digest are recorded only by a completion.
transition :: proc(s: ^Store, drone: instruction.ID, event: instruction.Event, evidence := instruction.Digest{}, digest := instruction.Digest{}) -> (row: instruction.Row, reason: instruction.Reason, why: Error) {
	db := s.db
	key := drone
	proof, sum := evidence, digest
	completing := event.op == .Complete || event.op == .Reconcile
	if completing && cut_here(s, .Complete_Before) {return {}, .None, .Indeterminate}
	if why = run(db, "BEGIN IMMEDIATE"); why != .None {return}
	record: Record
	record, why = get(s, drone)
	if why != .None {return {}, .None, rollback(db, why)}
	old := record.row
	row, reason = instruction.step(old, event)
	if reason != .None {
		_ = rollback(db, .None)
		return
	}
	why = exec(db, "UPDATE receipt SET state=?, owner=?, fence=?, last_time=?, evidence=?, digest=? WHERE drone=? AND state=? AND owner=? AND fence=?", {
		i64(row.state), i64(row.owner), i64(row.fence), i64(row.last_time), proof[:], sum[:],
		key[:], i64(old.state), i64(old.owner), i64(old.fence),
	})
	if why == .None && sqlite3_changes(db) != 1 {why = .Conflict}
	if why != .None {return old, .None, rollback(db, why)}
	if e := run(db, "COMMIT"); e != .None {return old, .None, rollback(db, .Indeterminate)}
	lost := false
	#partial switch event.op {
	case .Claim: lost = cut_here(s, .Claim_Committed)
	case .Start: lost = cut_here(s, .Start_Committed)
	case .Complete, .Reconcile: lost = cut_here(s, .Complete_Committed)
	}
	if lost {why = .Indeterminate}
	return
}

// Count of one table, for independent acceptance checks of atomic intake.
rows :: proc(s: ^Store) -> (requests, edges, receipts: u64, why: Error) {
	requests = scalar(s.db, "SELECT count(*) FROM intake") or_return
	edges = scalar(s.db, "SELECT count(*) FROM edge") or_return
	receipts = scalar(s.db, "SELECT count(*) FROM receipt") or_return
	return
}
