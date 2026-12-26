#+build darwin
package meshserve

// Private sub task and outbox rows of <root>/mesh/mesh.sqlite. Admission and the
// schema version belong to meshstore, which the host asks first. Every call
// opens one checked connection, runs one transaction and closes it.

import store "../meshstore"
import "../sqlitefile"
import "core:strings"
import "core:sys/posix"

foreign import serve_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(default_calling_convention = "c")
foreign serve_sqlite {
	@(private)
	sqlite3_open_v2 :: proc(name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc(stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc(stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc(stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_get_autocommit :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_changes :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc(stmt: rawptr, col: i32) -> i32 ---
}

@(private)
OPEN_FLAGS :: 0x2 | 0x01000000 // read and write, no link following
@(private)
SUB_TASKS :: "CREATE TABLE IF NOT EXISTS sub_tasks (task_id TEXT PRIMARY KEY, topic TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL)"

@(private)
SUB_RUNS :: "CREATE TABLE IF NOT EXISTS sub_runs (task_id TEXT PRIMARY KEY, attempt_id INTEGER NOT NULL, drone_id TEXT NOT NULL, terminal_status TEXT, reason TEXT NOT NULL, output_bytes INTEGER NOT NULL, output_total INTEGER NOT NULL, output_sha256 TEXT NOT NULL, updated_at INTEGER NOT NULL)"

// The nonterminal predicate, unknown states included. It matches the WHERE
// clause of the live index term for term, so SQLite reads live rows only.
@(private)
LIVE_COUNT :: "SELECT count(*) FROM sub_tasks WHERE status <> 'terminal'"

@(private)
Value :: union {
	string,
	i64,
}

@(private)
private_path :: proc(path: cstring, mode: u32) -> bool {
	st: posix.stat_t
	if posix.lstat(path, &st) != .OK {
		return false
	}
	return u32(transmute(posix._mode_t)st.st_mode) == mode && u32(st.st_uid) == u32(posix.geteuid())
}

@(private)
rc_error :: proc(rc: i32) -> store.Error {
	switch rc & 255 {
	case 0, 100, 101: return .None
	case 5, 6: return .Busy
	case 7: return .Out_Of_Memory
	case 1, 11, 19, 26: return .Corrupt
	}
	return .IO
}

@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Value) -> (stmt: rawptr, err: store.Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != 0 {
		if stmt != nil {
			sqlite3_finalize(stmt)
		}
		return nil, rc_error(rc)
	}
	for arg, i in args {
		switch v in arg {
		case string:
			empty: u8
			data: rawptr = raw_data(v)
			if len(v) == 0 {
				data = &empty
			}
			rc = sqlite3_bind_text(stmt, i32(i + 1), data, i32(len(v)), rawptr(~uintptr(0)))
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		}
		if rc != 0 {
			sqlite3_finalize(stmt)
			return nil, rc_error(rc)
		}
	}
	return stmt, .None
}

@(private)
run :: proc(db: rawptr, sql: cstring, args: ..Value) -> store.Error {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {
			return .None
		}
		if rc != 100 {
			return rc_error(rc)
		}
	}
}

@(private)
number :: proc(db: rawptr, sql: cstring, args: ..Value) -> (n: i64, err: store.Error) {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	// SQLITE_STMTSTATUS_VM_STEP
	when ODIN_TEST {vm_steps += int(sqlite3_stmt_status(stmt, 4, 0))}
	if rc != 100 {
		return 0, rc == 101 ? .Corrupt : rc_error(rc)
	}
	return sqlite3_column_int64(stmt, 0), .None
}

@(private)
close_db :: proc(db: rawptr) {
	if sqlite3_get_autocommit(db) == 0 {
		_ = run(db, "ROLLBACK")
	}
	sqlite3_close(db)
}

when ODIN_TEST {
	// How the next commit of this thread fails: with the transaction still
	// open, rolled back, or committed all the same. No product build has these.
	@(private)
	Commit_Fault :: enum u8 {
		None,
		Refused,
		Rolled_Back,
		Committed,
	}
	@(private, thread_local)
	commit_fault: Commit_Fault
}

// The one commit of a task transaction. As in meshstore: a failed commit that
// ended the transaction cannot be classified, so it is never a success and
// never a plain failure. Otherwise close_db rolls back and the error stands.
@(private)
commit_task :: proc(db: rawptr) -> store.Error {
	err: store.Error
	when ODIN_TEST {
		fault := commit_fault
		commit_fault = .None
		switch fault {
		case .None: err = run(db, "COMMIT")
		case .Refused: err = .IO
		case .Rolled_Back:
			_ = run(db, "ROLLBACK")
			err = .IO
		case .Committed:
			_ = run(db, "COMMIT")
			err = .IO
		}
	} else {
		err = run(db, "COMMIT")
	}
	if err == .None {return .None}
	return .Indeterminate if sqlite3_get_autocommit(db) != 0 else err
}

when ODIN_TEST {
	@(default_calling_convention = "c")
	foreign serve_sqlite {
		@(private)
		sqlite3_stmt_status :: proc(stmt: rawptr, op, reset: i32) -> i32 ---
	}
	// VM steps of this thread's counting statements: what they visit, whether
	// by table scan or by index.
	@(private, thread_local)
	vm_steps: int

	// A test changes the name around the SQLite open and counts the opens and
	// writer attempts of this thread. No product build has these.
	@(private, thread_local)
	before_open, after_open: proc()
	@(private, thread_local)
	db_opens, writer_begins: int
}

// The name is a private regular file of this user with one link. It is only
// inspected: closing a descriptor of ours would drop the locks another
// connection of this process holds.
@(private)
leaf_at :: proc(dir: posix.FD) -> (leaf: sqlitefile.Leaf, ok: bool) {
	st: posix.stat_t
	if posix.fstatat(dir, store.DB_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK || !sqlitefile.private_file(st) {
		return {}, false
	}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

// A connection that holds the file the private name led to, before any SQL.
@(private)
connect :: proc(root: string) -> (db: rawptr, err: store.Error) {
	dir, derr := strings.concatenate({root, "/mesh"}, context.temp_allocator)
	file, ferr := strings.concatenate({root, "/mesh/mesh.sqlite"}, context.temp_allocator)
	if derr != nil || ferr != nil {
		return nil, .Out_Of_Memory
	}
	cdir, cderr := strings.clone_to_cstring(dir, context.temp_allocator)
	cfile, cferr := strings.clone_to_cstring(file, context.temp_allocator)
	if cderr != nil || cferr != nil {
		return nil, .Out_Of_Memory
	}
	held := posix.open(cdir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if held < 0 {
		return nil, .Unsafe
	}
	defer posix.close(held)
	st: posix.stat_t
	if !private_path(cdir, 0o040700) || posix.fstat(held, &st) != .OK {
		return nil, .Unsafe
	}
	pinned, admitted := leaf_at(held)
	if !admitted {
		return nil, .Unsafe
	}
	// As meshstore does, before SQLite can follow or replay one.
	store.check_sidecars(held) or_return
	when ODIN_TEST {
		db_opens += 1
		if before_open != nil {before_open()}
	}
	opened: rawptr
	rc := sqlite3_open_v2(cfile, &opened, OPEN_FLAGS, sqlitefile.VFS)
	when ODIN_TEST {if after_open != nil {after_open()}}
	if rc != 0 {
		sqlite3_close(opened)
		return nil, rc_error(rc)
	}
	named: posix.stat_t
	again, still := leaf_at(held)
	if !sqlitefile.opened_file_is(opened, pinned.device, pinned.inode) || !still || again != pinned ||
	   posix.lstat(cdir, &named) != .OK || named.st_dev != st.st_dev || named.st_ino != st.st_ino {
		sqlite3_close(opened)
		return nil, .Unsafe
	}
	if err = store.configure_connection(opened); err != .None {
		sqlite3_close(opened)
		return nil, err
	}
	return opened, .None
}

// An immediate transaction on the existing private database.
@(private)
open_db :: proc(root: string) -> (db: rawptr, err: store.Error) {
	opened := connect(root) or_return
	err = start_txn(opened)
	if err != .None {
		close_db(opened)
		return nil, err
	}
	return opened, .None
}

// A deferred read transaction: no writer is asked, and close_db releases it.
@(private)
open_read :: proc(root: string) -> (db: rawptr, err: store.Error) {
	opened := connect(root) or_return
	err = run(opened, "BEGIN")
	// The first statement that reads takes the snapshot.
	if err == .None {err = check_identity(opened)}
	if err != .None {
		close_db(opened)
		return nil, err
	}
	return opened, .None
}

@(private)
check_identity :: proc(db: rawptr) -> store.Error {
	app := number(db, "PRAGMA application_id") or_return
	version := number(db, "PRAGMA user_version") or_return
	if app != store.APPLICATION_ID || version != store.SCHEMA_VERSION {
		return .Unsupported
	}
	return .None
}

@(private)
start_txn :: proc(db: rawptr) -> store.Error {
	when ODIN_TEST {writer_begins += 1}
	run(db, "BEGIN IMMEDIATE") or_return
	return check_identity(db)
}

// Create the sub task tables of an admitted store and the live-work index, on a
// new store and on one made before the index existed. A foreign object that
// holds the index name is refused, never replaced.
prepare_sub_tasks :: proc(root: string) -> store.Error {
	db := open_db(root) or_return
	defer close_db(db)
	run(db, SUB_TASKS) or_return
	run(db, SUB_RUNS) or_return
	if (number(db, "SELECT count(*) FROM sqlite_master WHERE name = ?1", store.SUB_TASKS_LIVE_INDEX) or_return) == 0 {
		run(db, store.SUB_TASKS_LIVE_DDL) or_return
	}
	if (number(db, "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = ?1 AND tbl_name = 'sub_tasks' AND sql = ?2", store.SUB_TASKS_LIVE_INDEX, store.SUB_TASKS_LIVE_DDL) or_return) != 1 {
		return .Unsupported
	}
	return commit_task(db)
}

// The zero value admits nothing.
Admit_Outcome :: enum u8 {
	Duplicate,
	Full,
	Created,
}

// Admit one task and its outbox record in one transaction. A repeated task id
// changes nothing and is reported before a full node. max_drones zero means no
// limit. target is empty while no main peer is enrolled.
admit_task :: proc(root: string, task: Sub_Task, target: string, now_sec: i64, max_drones := 0) -> (outcome: Admit_Outcome, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	found := number(db, "SELECT count(*) FROM sub_tasks WHERE task_id = ?1", task.task_id) or_return
	if found != 0 {
		return .Duplicate, .None
	}
	if max_drones > 0 {
		busy := number(db, LIVE_COUNT) or_return
		if !has_room(busy, max_drones) {
			return .Full, .None
		}
	}
	run(db, "INSERT INTO sub_tasks(task_id, topic, payload, status, created_at) VALUES(?1, ?2, ?3, 'pending', ?4)", task.task_id, task.topic, task.payload, now_sec) or_return
	key, kerr := strings.concatenate({"sub-task:", task.task_id}, context.temp_allocator)
	if kerr != nil {
		return .Duplicate, .Out_Of_Memory
	}
	run(db, "INSERT INTO outbox(message_key, target_env, payload) VALUES(?1, ?2, CAST(?3 AS BLOB))", key, target, task.payload) or_return
	commit_task(db) or_return
	return .Created, .None
}

queue_counts :: proc(root: string) -> (tasks, queued: i64, err: store.Error) {
	db := open_db(root) or_return
	defer close_db(db)
	tasks = number(db, "SELECT count(*) FROM sub_tasks") or_return
	queued = number(db, "SELECT count(*) FROM outbox") or_return
	return tasks, queued, .None
}
