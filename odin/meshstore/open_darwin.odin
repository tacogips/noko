#+build darwin
package meshstore

// Private root admission, connection lifetime, schema and commit. The caller
// supplies an existing private root. Only mesh/mesh.sqlite is appended. Links
// are never followed and permissions are never repaired.

import "../sqlitefile"
import "core:strings"
import "core:sys/posix"

foreign import mesh_libc "system:c"

@(default_calling_convention = "c")
foreign mesh_libc {
	@(private, link_name = "mkdirat")
	mesh_mkdirat :: proc(dir: i32, path: cstring, mode: u16) -> i32 ---
	@(private, link_name = "flock")
	mesh_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "fchmod")
	mesh_fchmod :: proc(fd: i32, mode: u16) -> i32 ---
}

SUBDIR :: "mesh"
DB_NAME :: "mesh.sqlite"
APPLICATION_ID :: 1313557843
SCHEMA_VERSION :: 1
ROOT_MAX :: 900

FAULTS :: #config(MESH_FAULTS, false)

when FAULTS {
	// Test builds only. Fail after this many successful writes, zero disables.
	fail_after_writes: int
}

@(private)
Table :: struct {
	name: string,
	ddl:  cstring,
}

@(private)
TABLES := [8]Table {
	{"mesh_config", "CREATE TABLE mesh_config (singleton INTEGER PRIMARY KEY CHECK(singleton=1), env_id TEXT NOT NULL, role TEXT NOT NULL CHECK(role IN ('main','sub')), listen TEXT, tailscale_socket TEXT NOT NULL)"},
	{"peers", "CREATE TABLE peers (env_id TEXT NOT NULL PRIMARY KEY, peer_id TEXT NOT NULL UNIQUE, role TEXT NOT NULL CHECK(role IN ('main','sub')))"},
	{"mesh_peer_addrs", "CREATE TABLE mesh_peer_addrs (env_id TEXT NOT NULL PRIMARY KEY REFERENCES peers(env_id) ON DELETE CASCADE, addr TEXT)"},
	{"peer_bindings", "CREATE TABLE peer_bindings (env_id TEXT NOT NULL PRIMARY KEY REFERENCES peers(env_id) ON DELETE CASCADE, peer_id TEXT NOT NULL, binding TEXT)"},
	{"delegate_policy", "CREATE TABLE delegate_policy (env TEXT NOT NULL PRIMARY KEY, allow_tags TEXT NOT NULL)"},
	{"telemetry_cache", "CREATE TABLE telemetry_cache (env TEXT NOT NULL PRIMARY KEY, snapshot TEXT NOT NULL, received_at INTEGER NOT NULL)"},
	{"outbox", "CREATE TABLE outbox (message_key TEXT NOT NULL PRIMARY KEY, target_env TEXT NOT NULL, payload BLOB NOT NULL)"},
	{"dead_letters", "CREATE TABLE dead_letters (message_key TEXT NOT NULL PRIMARY KEY, target_env TEXT NOT NULL, payload BLOB NOT NULL)"},
}

@(private)
Mode :: enum u8 {
	Read, // snapshot of an existing store
	Write, // immediate transaction on an existing store
	Init, // immediate transaction that may create the store
}

@(private)
Conn :: struct {
	db:     rawptr,
	dir:    posix.FD,
	in_txn: bool,
}

@(private)
Identity :: struct {
	device: i32,
	inode:  u64,
}

@(private)
sys_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
private_dir :: proc(fd: posix.FD) -> (Identity, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return {}, false
	}
	if sys_mode(st) != 0o040700 || u32(st.st_uid) != u32(posix.geteuid()) {
		return {}, false
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, true
}

// Absolute and bounded, with no empty, dot or dot-dot component.
@(private)
path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > ROOT_MAX || path[0] != '/' {
		return false
	}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {
				return false
			}
			continue
		}
		part := path[start:i]
		start = i + 1
		if len(part) == 0 || part == "." || part == ".." {
			return false
		}
	}
	return true
}

// Walk from the filesystem root without following any link.
@(private)
open_root :: proc(root: string) -> (dir: posix.FD, err: Error) {
	if !path_ok(root) {
		return -1, .Invalid
	}
	dir = posix.open("/", {.DIRECTORY, .CLOEXEC})
	if dir < 0 {
		return -1, .IO
	}
	start := 1
	for i in 1 ..= len(root) {
		if i < len(root) && root[i] != '/' {
			continue
		}
		name, cerr := strings.clone_to_cstring(root[start:i], context.temp_allocator)
		start = i + 1
		if cerr != nil {
			posix.close(dir)
			return -1, .Out_Of_Memory
		}
		child := posix.openat(dir, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		posix.close(dir)
		if child < 0 {
			return -1, .Unsafe
		}
		dir = child
	}
	if _, ok := private_dir(dir); !ok {
		posix.close(dir)
		return -1, .Unsafe
	}
	return dir, .None
}

@(private)
open_subdir :: proc(root_fd: posix.FD, create: bool) -> (dir: posix.FD, present: bool, err: Error) {
	dir = posix.openat(root_fd, SUBDIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		if posix.errno() != .ENOENT {
			return -1, false, .Unsafe
		}
		if !create {
			return -1, false, .None
		}
		made := mesh_mkdirat(i32(root_fd), SUBDIR, 0o700) == 0
		if !made && posix.errno() != .EEXIST {
			return -1, false, .IO
		}
		dir = posix.openat(root_fd, SUBDIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if dir < 0 {
			return -1, false, .Unsafe
		}
		// Only a directory this call made has its mode set.
		if made && mesh_fchmod(i32(dir), 0o700) != 0 {
			posix.close(dir)
			return -1, false, .IO
		}
	}
	if _, ok := private_dir(dir); !ok {
		posix.close(dir)
		return -1, false, .Unsafe
	}
	return dir, true, .None
}

// The database is inspected by name, never opened here: closing a descriptor of
// ours would drop the locks another connection of this process holds.
@(private)
check_file :: proc(dir: posix.FD, create: bool) -> (id: Identity, present: bool, err: Error) {
	leaf, admission := sqlitefile.admit(dir, DB_NAME, create)
	switch admission {
	case .Admitted: return Identity{i32(leaf.device), leaf.inode}, true, .None
	case .Absent: return {}, false, .None
	case .Unsafe: return {}, false, .Unsafe
	case .Io: return {}, false, .IO
	}
	return {}, false, .IO
}

// The sidecars of the database in the checked mesh directory dir, before SQLite
// opens it: a journal must be private, and write ahead log files are refused.
// The task connections of odin/meshserve ask the same.
check_sidecars :: proc(dir: posix.FD) -> Error {
	st: posix.stat_t
	journal := sidecar_stat(dir, DB_NAME + "-journal", &st) or_return
	if journal && !sqlitefile.private_file(st) {
		return .Unsafe
	}
	// Only rollback journaling is supported.
	for name in ([2]cstring{DB_NAME + "-wal", DB_NAME + "-shm"}) {
		if sidecar_stat(dir, name, &st) or_return {
			return .Unsupported
		}
	}
	return .None
}

when ODIN_TEST {
	// The sidecar whose stat fails with EIO on this thread. No product build has
	// this.
	@(private, thread_local)
	failing_sidecar: string

	// For the tests of another package that shares check_sidecars. "" ends it.
	// name is borrowed until then.
	fail_sidecar_for_test :: proc(name: string) {
		failing_sidecar = name
	}
}

// Only ENOENT is absence. A stat that failed otherwise says nothing about the
// name, so the store is refused.
@(private = "file")
sidecar_stat :: proc(dir: posix.FD, name: cstring, st: ^posix.stat_t) -> (present: bool, err: Error) {
	result := posix.fstatat(dir, name, st, {.SYMLINK_NOFOLLOW})
	when ODIN_TEST {
		if failing_sidecar == string(name) {
			result = .FAIL
			posix.errno(.EIO)
		}
	}
	if result == .OK {return true, .None}
	if posix.errno() != .ENOENT {return false, .IO}
	return false, .None
}

// The names still lead to the checked directory and file after SQLite opened.
@(private)
same_identity :: proc(root: string, dir: posix.FD, file: Identity) -> bool {
	held, held_ok := private_dir(dir)
	root_fd, rerr := open_root(root)
	if rerr != .None {
		return false
	}
	defer posix.close(root_fd)
	again, present, serr := open_subdir(root_fd, false)
	if serr != .None || !present {
		return false
	}
	defer posix.close(again)
	found, found_ok := private_dir(again)
	st: posix.stat_t
	if posix.fstatat(again, DB_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK || !sqlitefile.private_file(st) {
		return false
	}
	return held_ok && found_ok && held == found && file == Identity{i32(st.st_dev), u64(st.st_ino)}
}

when ODIN_TEST {
	// The handles this thread's connections took and released, and the number
	// of the last directory descriptor. No product build has these.
	@(private, thread_local)
	dirs_held, dirs_closed, dbs_held, dbs_closed: int
	@(private, thread_local)
	held_dir: posix.FD
}

@(private)
close_conn :: proc(c: ^Conn) {
	when ODIN_TEST {
		if c.db != nil {dbs_closed += 1}
		if c.dir >= 0 {dirs_closed += 1}
	}
	if c.db != nil {
		if c.in_txn {
			_ = exec(c.db, "ROLLBACK")
			c.in_txn = false
		}
		_ = sqlite3_close(c.db)
		c.db = nil
	}
	if c.dir >= 0 {
		posix.close(c.dir)
		c.dir = -1
	}
}

when ODIN_TEST {
	// The whole-store checks this thread stepped. No product build has these.
	@(private, thread_local)
	quick_checks, key_checks: int
}

when ODIN_TEST {
	// A test changes the name around the SQLite open. No product build has these.
	@(private, thread_local)
	before_open, after_open: proc()
}

when ODIN_TEST {
	// The length cap in effect on a live connection, borrowed for the call and
	// read without a change. For the tests of a package that shares
	// configure_connection.
	length_limit_for_test :: proc(db: rawptr) -> int {
		return int(sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1))
	}
}

// What every connection to the mesh database sets before its transaction: the
// busy wait, the length cap, the pragmas and proof that foreign keys are
// enforced. db is a handle of the pinned SQLite archive, borrowed for the call.
configure_connection :: proc(db: rawptr) -> Error {
	if sqlite3_busy_timeout(db, BUSY_MS) != SQLITE_OK || sqlite3_limit(db, SQLITE_LIMIT_LENGTH, LENGTH_LIMIT) < 0 {
		return .IO
	}
	exec(db, "PRAGMA foreign_keys=ON") or_return
	exec(db, "PRAGMA trusted_schema=OFF") or_return
	exec(db, "PRAGMA synchronous=FULL") or_return
	exec(db, "PRAGMA fullfsync=ON") or_return
	enforced := scalar(db, "PRAGMA foreign_keys") or_return
	return .None if enforced == 1 else .Unsupported
}

// One checked connection inside its transaction. When present is false or err
// is set, everything is already closed and c is inert: no handle, dir -1.
@(private)
open_conn :: proc(root: string, mode: Mode) -> (c: Conn, present: bool, err: Error) {
	c.dir = -1
	// lifetime: own holds every handle until the last line moves it to c; the
	// defer closes only what is still in own, so c never names a closed handle.
	own := Conn{dir = -1}
	defer close_conn(&own)
	root_fd := open_root(root) or_return
	defer posix.close(root_fd)
	dir, has_dir := open_subdir(root_fd, mode == .Init) or_return
	if !has_dir {
		return
	}
	own.dir = dir
	when ODIN_TEST {
		dirs_held += 1
		held_dir = dir
	}
	file, has_file := check_file(own.dir, mode == .Init) or_return
	if !has_file {
		return
	}
	check_sidecars(own.dir) or_return
	full, cerr := strings.concatenate({root, "/", SUBDIR, "/", DB_NAME}, context.temp_allocator)
	if cerr != nil {
		return c, false, .Out_Of_Memory
	}
	name, nerr := strings.clone_to_cstring(full, context.temp_allocator)
	if nerr != nil {
		return c, false, .Out_Of_Memory
	}
	when ODIN_TEST {if before_open != nil {before_open()}}
	rc := sqlite3_open_v2(name, &own.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, sqlitefile.VFS)
	when ODIN_TEST {
		if own.db != nil {dbs_held += 1}
		if after_open != nil {after_open()}
	}
	if rc != SQLITE_OK {
		return c, false, rc_error(rc)
	}
	// SQLite opened by path: it must hold the admitted file before any SQL runs,
	// and the names must still lead to it.
	if !sqlitefile.opened_file_is(own.db, u64(file.device), file.inode) || !same_identity(root, own.dir, file) {
		return c, false, .Unsafe
	}
	configure_connection(own.db) or_return
	begin: cstring = "BEGIN IMMEDIATE"
	if mode == .Read {
		begin = "BEGIN"
	}
	exec(own.db, begin) or_return
	own.in_txn = true
	found := validate(own.db, mode == .Init) or_return
	if !found {
		return
	}
	c, own = own, {dir = -1}
	present = true
	return
}

// Every mutating statement passes here so that test builds can interrupt it.
@(private)
change :: proc(db: rawptr, sql: cstring, args: ..Arg) -> Error {
	exec(db, sql, ..args) or_return
	when FAULTS {
		if fail_after_writes > 0 {
			fail_after_writes -= 1
			if fail_after_writes == 0 {
				return .IO
			}
		}
	}
	return .None
}

@(private)
migrate :: proc(db: rawptr) -> Error {
	for table in TABLES {
		change(db, table.ddl) or_return
	}
	change(db, "PRAGMA application_id=1313557843") or_return
	return change(db, "PRAGMA user_version=1")
}

// Identified version, exact tables, nothing attached to them, sound keys.
@(private)
validate :: proc(db: rawptr, may_init: bool) -> (present: bool, err: Error) {
	app := scalar(db, "PRAGMA application_id") or_return
	version := scalar(db, "PRAGMA user_version") or_return
	objects := scalar(db, "SELECT count(*) FROM sqlite_master") or_return
	if app == 0 && version == 0 && objects == 0 {
		if !may_init {
			return false, .None
		}
		migrate(db) or_return
	} else if app != APPLICATION_ID || version != SCHEMA_VERSION {
		return false, .Unsupported
	}
	for table in TABLES {
		found := scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1 AND sql=?2", table.name, string(table.ddl)) or_return
		if found != 1 {
			return false, .Corrupt
		}
	}
	attached := scalar(db, `SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','index') AND sql IS NOT NULL AND lower(tbl_name) IN ('mesh_config','peers','mesh_peer_addrs','peer_bindings','delegate_policy','telemetry_cache','outbox','dead_letters')`) or_return
	referring := scalar(db, `SELECT count(*) FROM sqlite_master m, pragma_foreign_key_list(m.name) f WHERE m.type='table' AND lower(f."table") IN ('mesh_config','peers','mesh_peer_addrs','peer_bindings','delegate_policy','telemetry_cache','outbox','dead_letters') AND m.name NOT IN ('mesh_peer_addrs','peer_bindings')`) or_return
	if attached != 0 || referring != 0 {
		return false, .Unsupported
	}
	when ODIN_TEST {quick_checks += 1}
	sound := text_is(db, "PRAGMA quick_check", "ok") or_return
	if !sound {
		return false, .Corrupt
	}
	journal := text_is(db, "PRAGMA journal_mode", "delete") or_return
	if !journal {
		return false, .Unsupported
	}
	consistent(db) or_return
	return true, .None
}

// No broken foreign key, and every peer differs from the configured node in
// both role and environment.
@(private)
consistent :: proc(db: rawptr) -> Error {
	stmt := prepare(db, "PRAGMA foreign_key_check", nil) or_return
	when ODIN_TEST {key_checks += 1}
	broken, err := next_row(stmt)
	_ = sqlite3_finalize(stmt)
	if err != .None {
		return err
	}
	if broken {
		return .Corrupt
	}
	clashes := scalar(db, "SELECT count(*) FROM peers WHERE NOT EXISTS (SELECT 1 FROM mesh_config c WHERE c.singleton=1 AND c.role<>peers.role AND c.env_id<>peers.env_id)") or_return
	if clashes != 0 {
		return .Corrupt
	}
	return .None
}

// Commit once after all effects. A failed commit that ended the transaction
// cannot be classified, so the caller must reopen and inspect.
@(private)
commit :: proc(c: ^Conn) -> Error {
	consistent(c.db) or_return
	err := exec(c.db, "COMMIT")
	if err != .None {
		if sqlite3_get_autocommit(c.db) == 0 {
			return err
		}
		c.in_txn = false
		return .Indeterminate
	}
	c.in_txn = false
	return .None
}
