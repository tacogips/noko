// The one private SQLite file of the drones, and their locks
// (docs/migration/noko-delegate-agents.md, section 7). Every state change asks
// odin/delegate.step and is a conditional update. Returned data lives in the
// temporary allocator.
package delegatestore

import delegate "../"
import "../../agentaccess"
import "../../sqlitefile"
import "core:strings"
import "core:sys/posix"

DATABASE :: "drones.db"
APPLICATION_ID :: 1313752132
SCHEMA_VERSION :: 2

Status :: enum u8 {
	Ok,
	Absent,
	Unsafe,
	Foreign,
	Busy,
	Io,
	Not_Found,
	Stale,
}

Access :: enum u8 {
	Read,
	Write,
	Create,
}

Record :: delegate.Record

// Read only by the process that owns the drone.
Launch :: struct {
	text, executable, home: string,
}

Store :: struct {
	db: rawptr,
	version: i64,
}

@(private)
NOW :: "strftime('%Y-%m-%dT%H:%M:%fZ','now')"

@(private)
SCHEMA :: `CREATE TABLE drones(id TEXT PRIMARY KEY, topic TEXT NOT NULL, working_dir TEXT NOT NULL,
 model TEXT NOT NULL, reason TEXT NOT NULL, detail TEXT NOT NULL, usage TEXT NOT NULL,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL, agent INTEGER NOT NULL, access_level INTEGER NOT NULL,
 access_source INTEGER NOT NULL, state INTEGER NOT NULL, cancel_requested INTEGER NOT NULL,
 events INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL, answer_total INTEGER NOT NULL,
 started_ms INTEGER NOT NULL, deadline_ms INTEGER NOT NULL, text TEXT NOT NULL, executable TEXT NOT NULL,
 home TEXT NOT NULL, answer BLOB NOT NULL) STRICT`

@(private)
COLUMNS :: `id,topic,working_dir,model,reason,detail,usage,created_at,updated_at,agent,access_level,
 access_source,state,cancel_requested,events,elapsed_ms,answer_total,started_ms,deadline_ms,length(answer)`

// Regular, ours, one link and closed to group and others.
@(private)
leaf_status :: proc(dir_fd: i32) -> Status {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir_fd), DATABASE, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return posix.errno() == .ENOENT ? .Absent : .Unsafe
	}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & 0o170000 != 0o100000 || st.st_uid != posix.geteuid() || st.st_nlink != 1 || mode & 0o077 != 0 {
		return .Unsafe
	}
	return .Ok
}

// A database with no table and no identity is a new one.
@(private)
identity :: proc(db: rawptr) -> (version: i64, status: Status) {
	stmt := prepare(db, "SELECT application_id,user_version,(SELECT count(*) FROM sqlite_schema) FROM pragma_application_id(),pragma_user_version()", nil) or_return
	defer _ = sqlite3_finalize(stmt)
	next_row(stmt) or_return
	application := sqlite3_column_int64(stmt, 0)
	v := sqlite3_column_int64(stmt, 1)
	if application == 0 && v == 0 && sqlite3_column_int64(stmt, 2) == 0 {return 0, .Ok}
	if application != APPLICATION_ID || (v != 1 && v != SCHEMA_VERSION) {return 0, .Foreign}
	return v, .Ok
}

@(private)
create_schema :: proc(s: ^Store, can_upgrade: bool) -> Status {
	begin(s) or_return
	// Another opener may have created or upgraded it before BEGIN.
	version, status := identity(s.db)
	if status == .Ok && version == 1 && !can_upgrade {status = .Busy}
	if status == .Ok && version == 0 {
		_, status = execute(s.db, SCHEMA)
		if status == .Ok {_, status = execute(s.db, "PRAGMA application_id=1313752132")}
	}
	if status == .Ok && version < SCHEMA_VERSION {
		// Refuse lookalike databases before marking them as our v2 schema.
		stmt: rawptr
		stmt, status = prepare(s.db, "SELECT " + COLUMNS + ",text,executable,home,answer FROM drones LIMIT 0", nil)
		if status == .Ok && sqlite3_finalize(stmt) != SQLITE_OK {status = .Io}
		if status == .Ok {_, status = execute(s.db, LAUNCH_SCHEMA)}
		if status == .Ok {_, status = execute(s.db, "PRAGMA user_version=2")}
	}
	status = finish(s, status)
	if status == .Ok {s.version = SCHEMA_VERSION}
	return status
}

when ODIN_TEST {
	// A test reports the creator's close as failed after it really closed, and
	// counts the connections this thread opens. No product build has these.
	@(private, thread_local)
	fail_creator_close: bool
	@(private, thread_local)
	sqlite_opens: int
}

// Closed once and never retried: the descriptor is gone whatever close reports.
@(private)
close_creator :: proc(fd: posix.FD) -> bool {
	closed := posix.close(fd) == .OK
	when ODIN_TEST {
		if fail_creator_close {
			fail_creator_close = false
			closed = false
		}
	}
	return closed
}

// The leaf, created when access asks for it. Creation and its close happen
// under the process gate: a close of ours on a database that another thread
// already opened would drop that thread's SQLite locks.
@(private)
admit_leaf :: proc(dir_fd: i32, access: Access) -> (status: Status) {
	sqlitefile.lock_names()
	defer sqlitefile.unlock_names()
	status = leaf_status(dir_fd)
	if status != .Absent || access != .Create {return}
	fd, e := open_retry(dir_fd, DATABASE, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC})
	if fd >= 0 {
		// A new file whose close failed is not one to hand to SQLite.
		if !close_creator(fd) {return .Io}
	} else if e != .EEXIST {
		return .Io
	}
	return leaf_status(dir_fd)
}

// .Absent when there is no database and access does not create one. Never
// repairs a database that is not ours.
open :: proc(dir_fd: i32, dir_path: string, access: Access, host: ^Lock = nil) -> (Store, Status) {
	return open_database(dir_fd, dir_path, access, host, false)
}

// Inspection must not trigger SQLite recovery or create sidecar files.
open_inspection :: proc(dir_fd: i32, dir_path: string) -> (Store, Status) {
	for name in ([3]cstring{"drones.db-wal", "drones.db-shm", "drones.db-journal"}) {
		meta: posix.stat_t
		if posix.fstatat(posix.FD(dir_fd), name, &meta, {.SYMLINK_NOFOLLOW}) == .OK {return {}, .Busy}
		if posix.errno() != .ENOENT {return {}, .Unsafe}
	}
	return open_database(dir_fd, dir_path, .Read, nil, true)
}

@(private)
open_database :: proc(dir_fd: i32, dir_path: string, access: Access, host: ^Lock, inspection: bool) -> (s: Store, status: Status) {
	status = admit_leaf(dir_fd, access)
	if status != .Ok {return {}, status}
	pin: Inspection_Leaf
	if inspection {
		var_ok: bool
		pin, var_ok = identify_inspection_leaf(dir_fd)
		if !var_ok {return {}, .Unsafe}
	}
	// An empty path would open a private throwaway database.
	full, ferr := strings.concatenate({dir_path, "/", DATABASE}, context.temp_allocator)
	if ferr != nil {return {}, .Io}
	path, perr := strings.clone_to_cstring(full, context.temp_allocator)
	if perr != nil {return {}, .Io}
	db: rawptr
	when ODIN_TEST {sqlite_opens += 1}
	// Reading may have to roll back a journal that a killed writer left.
	mode := i32(1) if inspection else OPEN_READWRITE // SQLITE_OPEN_READONLY
	if sqlite3_open_v2(path, &db, mode | OPEN_FULLMUTEX | OPEN_NOFOLLOW, nil) != SQLITE_OK {
		_ = sqlite3_close(db)
		return {}, .Io
	}
	_ = sqlite3_busy_timeout(db, 2000)
	version, identified := identity(db)
	store := Store{db, version}
	if identified == .Ok {
		if version == 0 && access != .Create {identified = .Absent}
		if version < SCHEMA_VERSION && access == .Create {
			identified = ensure_schema(&store, dir_fd, host)
		}
	}
	if identified != .Ok {
		_ = sqlite3_close(db)
		return {}, identified
	}
	if inspection {
		if after, verified := identify_inspection_leaf(dir_fd); !verified || after != pin {
			_ = sqlite3_close(db)
			return {}, .Unsafe
		}
	}
	return store, .Ok
}

@(private)
Inspection_Leaf :: struct {device, inode: u64}

@(private)
identify_inspection_leaf :: proc(dir_fd: i32) -> (Inspection_Leaf, bool) {
	meta: posix.stat_t
	if posix.fstatat(posix.FD(dir_fd), DATABASE, &meta, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !posix.S_ISREG(meta.st_mode) || meta.st_uid != posix.geteuid() ||
	   meta.st_nlink != 1 || u32(transmute(posix._mode_t)meta.st_mode) & 0o077 != 0 {return {}, false}
	return {u64(u32(meta.st_dev)), u64(meta.st_ino)}, true
}

// A v1 host that already opened SQLite has to exit before any v2
// writer can publish evidence. A v1 host that opens afterward rejects v2.
@(private)
ensure_schema :: proc(s: ^Store, dir_fd: i32, host: ^Lock) -> Status {
	if host != nil {
		if !host.held || host.dir_fd != dir_fd || string(cstring(raw_data(host.name[:]))) != HOST_LOCK {return .Unsafe}
		return create_schema(s, true)
	}
	if s.version == 0 {
		status := create_schema(s, false)
		if status != .Busy {return status}
		// A v1 creator can win between the initial read and BEGIN.
		version, identified := identity(s.db)
		if identified != .Ok {return identified}
		if version != 1 {return status}
	}
	migration: Lock
	switch lock_acquire(&migration, dir_fd, HOST_LOCK, true) {
	case .Held: return .Busy
	case .Failed: return .Io
	case .Free:
	}
	defer lock_release(&migration)
	return create_schema(s, true)
}

close :: proc(s: ^Store) {
	_ = close_checked(s)
}

// A scoped reader checks close before publishing results.
close_checked :: proc(s: ^Store) -> bool {
	if s.db != nil && sqlite3_close(s.db) != SQLITE_OK {
		// Release the connection even if SQLite must wait for an outstanding
		// statement. Report the failed synchronous close to the caller.
		_ = sqlite3_close_v2(s.db)
		s^ = {}
		return false
	}
	s^ = {}
	return true
}

// SQLite compares the opened VFS file with the directory entry it opened.
named_database :: proc(s: ^Store) -> bool {
	SQLITE_FCNTL_HAS_MOVED :: i32(20)
	moved: i32
	return s.db != nil && sqlite3_file_control(s.db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK && moved == 0
}

// r is complete only when status is Ok.
@(private)
read_record :: proc(stmt: rawptr, allocation: ^bool = nil) -> (r: Record, status: Status) {
	texts := [9]^string{&r.id, &r.topic, &r.working_dir, &r.model, &r.reason, &r.detail, &r.usage, &r.created_at, &r.updated_at}
	for target, col in texts {
		target^ = text_at(stmt, i32(col), allocation) or_return
	}
	r.agent = delegate.Agent(clamp(sqlite3_column_int64(stmt, 9), 0, i64(max(delegate.Agent))))
	r.access.level = agentaccess.Level(clamp(sqlite3_column_int64(stmt, 10), 0, i64(max(agentaccess.Level))))
	r.access.source = agentaccess.Source(clamp(sqlite3_column_int64(stmt, 11), 0, i64(max(agentaccess.Source))))
	// An unknown state is read as Unknown, which is terminal.
	state := sqlite3_column_int64(stmt, 12)
	r.state = state >= 0 && state <= i64(max(delegate.State)) ? delegate.State(state) : .Unknown
	r.cancel_requested = sqlite3_column_int64(stmt, 13) != 0
	r.events = sqlite3_column_int64(stmt, 14)
	r.elapsed_ms = sqlite3_column_int64(stmt, 15)
	r.answer_total = sqlite3_column_int64(stmt, 16)
	r.started_ms = sqlite3_column_int64(stmt, 17)
	r.deadline_ms = sqlite3_column_int64(stmt, 18)
	r.answer_bytes = sqlite3_column_int64(stmt, 19)
	return r, .Ok
}

get :: proc(s: ^Store, id: string) -> (Record, Status) {
	return get_record(s, id, nil)
}

@(private)
get_record :: proc(s: ^Store, id: string, allocation: ^bool) -> (r: Record, status: Status) {
	stmt := prepare(s.db, "SELECT " + COLUMNS + " FROM drones WHERE id=?", {id}) or_return
	status = next_row(stmt)
	if status == .Ok {r, status = read_record(stmt, allocation)}
	finalized := sqlite3_finalize(stmt)
	if status == .Ok && finalized != SQLITE_OK {status = .Io}
	if status != .Ok {r = {}}
	return
}

answer :: proc(s: ^Store, id: string) -> (text: string, status: Status) {
	stmt := prepare(s.db, "SELECT answer FROM drones WHERE id=?", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	status = next_row(stmt)
	if status == .Ok {text, status = blob_at(stmt, 0)}
	return
}

// Oldest first. An empty topic lists all.
list :: proc(s: ^Store, topic: string) -> (records: []Record, status: Status) {
	stmt := prepare(s.db, "SELECT " + COLUMNS + " FROM drones WHERE ?1='' OR topic=?1 ORDER BY id", {topic}) or_return
	defer _ = sqlite3_finalize(stmt)
	out := make([dynamic]Record, context.temp_allocator)
	for {
		status = next_row(stmt)
		if status == .Not_Found {return out[:], .Ok}
		if status != .Ok {return nil, status}
		record, read := read_record(stmt)
		if read != .Ok {return nil, read}
		if _, err := append(&out, record); err != nil {return nil, .Io}
	}
}

@(private)
ids :: proc(s: ^Store, sql: cstring) -> (out: []string, status: Status) {
	stmt := prepare(s.db, sql, nil) or_return
	defer _ = sqlite3_finalize(stmt)
	found := make([dynamic]string, context.temp_allocator)
	for {
		status = next_row(stmt)
		if status == .Not_Found {return found[:], .Ok}
		if status != .Ok {return nil, status}
		id := text_at(stmt, 0) or_return
		if _, err := append(&found, id); err != nil {return nil, .Io}
	}
}

// Drones that are Starting or Running (state values 1 and 2).
active :: proc(s: ^Store) -> ([]string, Status) {
	return ids(s, "SELECT id FROM drones WHERE state IN (1,2) ORDER BY id")
}

// The oldest queued drones, oldest first. .Not_Found when none is queued.
oldest_queued :: proc(s: ^Store) -> (id: string, status: Status) {
	found := ids(s, "SELECT id FROM drones WHERE state=0 ORDER BY id LIMIT 1") or_return
	if len(found) == 0 {return "", .Not_Found}
	return found[0], .Ok
}

@(private)
begin :: proc(s: ^Store) -> Status {
	_, status := execute(s.db, "BEGIN IMMEDIATE")
	return status
}

// Commits when the work succeeded, else rolls back and keeps the failure.
@(private)
finish :: proc(s: ^Store, status: Status) -> Status {
	result := status
	if result == .Ok {
		_, result = execute(s.db, "COMMIT")
	}
	if result != .Ok {_, _ = execute(s.db, "ROLLBACK")}
	return result
}

// Records the drone before anything is launched. `shared` names the other
// drones that may write to an overlapping folder.
insert :: proc(s: ^Store, r: Record, l: Launch, state: delegate.State) -> (shared: []string, status: Status) {
	begin(s) or_return
	shared, status = insert_row(s, r, l, state)
	status = finish(s, status)
	if status != .Ok {shared = nil}
	return
}

@(private)
insert_row :: proc(s: ^Store, r: Record, l: Launch, state: delegate.State) -> (shared: []string, status: Status) {
	shared, status = overlapping(s, r)
	if status == .Ok {
		_, status = execute(
			s.db,
			"INSERT INTO drones VALUES(?,?,?,?,'','',''," + NOW + "," + NOW + ",?,?,?,?,0,0,0,0,?,?,?,?,?,x'')",
			r.id,
			r.topic,
			r.working_dir,
			r.model,
			i64(r.agent),
			i64(r.access.level),
			i64(r.access.source),
			i64(state),
			r.started_ms,
			r.deadline_ms,
			l.text,
			l.executable,
			l.home,
		)
	}
	return
}

// Other drones that can write, still may run, and share the folder.
@(private)
overlapping :: proc(s: ^Store, r: Record) -> (shared: []string, status: Status) {
	if r.access.level == .Read_Only {return nil, .Ok}
	// State 7 is Unknown: a lost owner's agent may still run until its deadline.
	stmt := prepare(
		s.db,
		"SELECT id,working_dir FROM drones WHERE access_level<>? AND (state IN (0,1,2) OR " +
		"(state=7 AND reason='owner_lost' AND started_ms+deadline_ms>?)) ORDER BY id",
		{i64(agentaccess.Level.Read_Only), r.started_ms},
	) or_return
	defer _ = sqlite3_finalize(stmt)
	out := make([dynamic]string, context.temp_allocator)
	for {
		status = next_row(stmt)
		if status == .Not_Found {return out[:], .Ok}
		if status != .Ok {return nil, status}
		folder := text_at(stmt, 1) or_return
		if delegate.overlaps(folder, r.working_dir) {
			id := text_at(stmt, 0) or_return
			if _, err := append(&out, id); err != nil {return nil, .Io}
		}
	}
}

// One event applied to the current state, conditional on that state.
@(private)
apply :: proc(s: ^Store, id: string, event: delegate.Event, result: delegate.State, sql: cstring, args: []Value) -> Status {
	r, status := get(s, id)
	if status != .Ok {return status}
	next, ok := delegate.step(r.state, event, result)
	if !ok {return .Stale}
	// One checked allocation: a lost append would shift every later parameter.
	all, err := make([]Value, len(args) + 3, context.temp_allocator)
	if err != nil {return .Io}
	all[0] = i64(next)
	copy(all[1:], args)
	all[len(all) - 2] = id
	all[len(all) - 1] = i64(r.state)
	changed, ran := execute(s.db, sql, ..all)
	if ran != .Ok {return ran}
	return changed == 1 ? .Ok : .Stale
}

// Queued to Starting, for the one process that will launch.
claim :: proc(s: ^Store, id: string, now_ms: i64) -> (r: Record, l: Launch, status: Status) {
	begin(s) or_return
	r, l, status = claim_row(s, id, now_ms)
	status = finish(s, status)
	if status != .Ok {r, l = {}, {}}
	return
}

@(private)
claim_row :: proc(s: ^Store, id: string, now_ms: i64) -> (r: Record, l: Launch, status: Status) {
	apply(
		s,
		id,
		.Claim,
		.Starting,
		"UPDATE drones SET state=?,started_ms=?,updated_at=" + NOW + " WHERE id=? AND state=?",
		{now_ms},
	) or_return
	r, status = get(s, id)
	if status == .Ok {l, status = read_launch(s, id)}
	return
}

@(private)
read_launch :: proc(s: ^Store, id: string, allocation: ^bool = nil) -> (l: Launch, status: Status) {
	stmt := prepare(s.db, "SELECT text,executable,home FROM drones WHERE id=?", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	next_row(stmt) or_return
	l.text = text_at(stmt, 0, allocation) or_return
	l.executable = text_at(stmt, 1, allocation) or_return
	l.home = text_at(stmt, 2, allocation) or_return
	return l, .Ok
}

// Stores the counters of a running drone. The first event makes it Running.
progress :: proc(s: ^Store, id: string, events, elapsed_ms: i64) -> Status {
	begin(s) or_return
	r, status := get(s, id)
	if status == .Ok && r.state == .Starting && events > 0 {
		status = apply(s, id, .First_Event, .Running, "UPDATE drones SET state=? WHERE id=? AND state=?", nil)
	}
	if status == .Ok {
		changed: int
		changed, status = execute(
			s.db,
			"UPDATE drones SET events=?,elapsed_ms=?,updated_at=" + NOW + " WHERE id=? AND state IN (1,2)",
			events,
			elapsed_ms,
			id,
		)
		if status == .Ok && changed != 1 {status = .Stale}
	}
	return finish(s, status)
}

// Everything of a finished turn, written once in one transaction.
settle :: proc(
	s: ^Store,
	id: string,
	result: delegate.State,
	reason, detail, usage, answer: string,
	total: i64,
) -> Status {
	begin(s) or_return
	status := apply(
		s,
		id,
		.Settle,
		result,
		"UPDATE drones SET state=?,reason=?,detail=?,usage=?,answer=?,answer_total=?,updated_at=" + NOW +
		" WHERE id=? AND state=?",
		{reason, detail, usage, transmute([]u8)answer, total},
	)
	return finish(s, status)
}

// The owner of an active drone is gone. Nothing launches it again.
lost :: proc(s: ^Store, id: string) -> Status {
	begin(s) or_return
	status := apply(
		s,
		id,
		.Owner_Lost,
		.Unknown,
		"UPDATE drones SET state=?,reason='owner_lost',updated_at=" + NOW + " WHERE id=? AND state=?",
		nil,
	)
	return finish(s, status)
}

// A queued drone ends without ever having been launched.
withdraw :: proc(s: ^Store, id, reason: string) -> Status {
	begin(s) or_return
	return finish(s, withdraw_row(s, id, reason))
}

@(private)
withdraw_row :: proc(s: ^Store, id, reason: string) -> Status {
	return apply(
		s,
		id,
		.Withdraw,
		.Cancelled,
		"UPDATE drones SET state=?,reason=?,updated_at=" + NOW + " WHERE id=? AND state=?",
		{reason},
	)
}

// A queued drone is cancelled at once; an active one gets the request flag.
// Returns the state after the call.
request_cancel :: proc(s: ^Store, id: string) -> (state: delegate.State, status: Status) {
	begin(s) or_return
	r: Record
	r, status = get(s, id)
	state = r.state
	if status == .Ok {
		switch r.state {
		case .Queued:
			status = apply(
				s,
				id,
				.Withdraw,
				.Cancelled,
				"UPDATE drones SET state=?,reason='cancelled',cancel_requested=1,updated_at=" + NOW +
				" WHERE id=? AND state=?",
				nil,
			)
			state = .Cancelled
		case .Starting, .Running:
			_, status = execute(s.db, "UPDATE drones SET cancel_requested=1,updated_at=" + NOW + " WHERE id=?", id)
		case .Completed, .Truncated, .Failed_Error, .Cancelled, .Unknown:
		}
	}
	status = finish(s, status)
	return
}
