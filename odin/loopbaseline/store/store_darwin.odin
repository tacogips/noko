#+build darwin
// Private storage adapter of the loop baseline. One owner-only SQLite file in
// the private run root, separate from every run file and bound to the root
// identity. Uses only Hako's pinned SQLite archive. A missing file is the only
// absent store. Anything unsafe, foreign, newer or damaged is refused. The
// caller holds the shared run lock for the whole life of a Store.
package loopbaselinestore

import "core:crypto"
import "core:math/rand"
import "core:sys/posix"
import lb ".."

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

foreign import lb_libc "system:c"

@(default_calling_convention = "c")
foreign lb_libc {
	@(private, link_name = "openat")
	lb_openat :: proc(dir: i32, path: cstring, flags: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "fchmod")
	lb_fchmod :: proc(fd: i32, mode: u16) -> i32 ---
	@(private, link_name = "unlinkat")
	lb_unlinkat :: proc(dir: i32, path: cstring, flags: i32) -> i32 ---
	@(private, link_name = "renameatx_np")
	lb_rename_excl :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

LEAF :: "loop-baseline.sqlite"

@(private)
APPLICATION_ID :: 0x4e4b4c42
@(private)
RENAME_EXCL :: 0x4
@(private)
O_RDWR :: 0x2
@(private)
O_NOFOLLOW :: 0x100
@(private)
O_CREAT :: 0x200
@(private)
O_EXCL :: 0x800
@(private)
O_CLOEXEC :: 0x1000000
@(private)
OPEN_READONLY :: 0x1
@(private)
OPEN_READWRITE :: 0x2
@(private)
OPEN_NOFOLLOW :: 0x01000000
@(private)
ROW :: 100
@(private)
DONE :: 101
@(private)
INTEGER :: 1
@(private)
BLOB :: 4
@(private)
PATH_CAP :: 1100

@(private)
META_SQL :: "CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), root_device INTEGER NOT NULL, root_inode INTEGER NOT NULL) STRICT"
@(private)
ROWS_SQL :: "CREATE TABLE baselines (definition BLOB PRIMARY KEY CHECK(length(definition)=32), generation INTEGER NOT NULL CHECK(generation>=1), present INTEGER NOT NULL CHECK(present IN (0,1)), payload BLOB NOT NULL, digest BLOB NOT NULL CHECK(length(digest)=32)) STRICT"

Reason :: enum u8 {
	None,
	Busy,
	Unsafe,
	Foreign,
	Version,
	Corrupt,
	Full,
	Out_Of_Memory,
	Storage,
	Stale,
	Uncertain,
}

Store :: struct {
	root:       string, // borrowed until close
	definition: [32]u8,
	writable:   bool,
	root_fd:    i32,
	device:     u64,
	inode:      u64,
	file_inode: u64,
	db:         rawptr, // nil while no baseline file exists
	in_tx:      bool,
}

@(private)
sql_reason :: proc(rc: i32) -> Reason {
	switch rc & 255 {
	case 0, ROW, DONE: return .None
	case 5, 6: return .Busy
	case 7: return .Out_Of_Memory
	case 11, 26: return .Corrupt
	case 13: return .Full
	}
	return .Storage
}

@(private)
Arg :: union {
	i64,
	[]u8,
}

@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, reason: Reason) {
	if rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil); rc != 0 {
		_ = sqlite3_finalize(stmt)
		return nil, sql_reason(rc)
	}
	empty: u8
	for arg, i in args {
		rc: i32
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case []u8:
			data := raw_data(v)
			if len(v) == 0 { data = &empty }
			// SQLITE_TRANSIENT copies the bytes before returning.
			rc = sqlite3_bind_blob(stmt, i32(i + 1), data, i32(len(v)), rawptr(uintptr(max(uint))))
		}
		if rc != 0 {
			_ = sqlite3_finalize(stmt)
			return nil, sql_reason(rc)
		}
	}
	return stmt, .None
}

// Run one statement that returns no row.
@(private)
execute :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> Reason {
	stmt, reason := prepare(db, sql, args)
	if reason != .None { return reason }
	rc := sqlite3_step(stmt)
	fin := sqlite3_finalize(stmt)
	if rc != DONE { return .Storage if rc == ROW else sql_reason(rc) }
	return sql_reason(fin)
}

// Exactly one row with one integer column.
@(private)
scalar :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (value: i64, reason: Reason) {
	stmt: rawptr
	stmt, reason = prepare(db, sql, args)
	if reason != .None { return }
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != ROW { return 0, .Corrupt if rc == DONE else sql_reason(rc) }
	if sqlite3_column_type(stmt, 0) != INTEGER { return 0, .Corrupt }
	value = sqlite3_column_int64(stmt, 0)
	if rc = sqlite3_step(stmt); rc != DONE { return 0, .Corrupt }
	return value, .None
}

@(private)
expect :: proc(db: rawptr, sql: cstring, want: i64, otherwise: Reason, args: []Arg = nil) -> Reason {
	value, reason := scalar(db, sql, args)
	if reason != .None { return reason }
	return .None if value == want else otherwise
}

@(private)
leaf_name :: proc(buf: ^[64]u8, name: string) -> cstring {
	buf^ = {}
	copy(buf[:63], name)
	return cstring(&buf[0])
}

// 1 present and private, 0 absent, -1 anything else.
@(private)
leaf_state :: proc(s: ^Store, name: string) -> (state: int, inode: u64, size: i64) {
	buf: [64]u8
	st: posix.stat_t
	if posix.fstatat(posix.FD(s.root_fd), leaf_name(&buf, name), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return (0 if posix.errno() == .ENOENT else -1), 0, 0
	}
	mode := transmute(u16)st.st_mode
	if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || mode & 0o7777 != 0o600 ||
	   st.st_nlink != 1 || u64(st.st_dev) != s.device {
		return -1, 0, 0
	}
	return 1, u64(st.st_ino), i64(st.st_size)
}

@(private)
db_path :: proc(out: ^[PATH_CAP]u8, root, leaf: string) -> (cstring, bool) {
	out^ = {}
	if len(root) + 1 + len(leaf) >= PATH_CAP { return nil, false }
	n := copy(out[:], root)
	out[n] = '/'
	copy(out[n + 1:], leaf)
	return cstring(&out[0]), true
}

@(private)
connect :: proc(path: cstring, writable: bool) -> (db: rawptr, reason: Reason) {
	flags := i32(OPEN_READWRITE if writable else OPEN_READONLY) | OPEN_NOFOLLOW
	if rc := sqlite3_open_v2(path, &db, flags, nil); rc != 0 {
		if db != nil { _ = sqlite3_close(db) }
		return nil, sql_reason(rc)
	}
	ok := false
	defer if !ok {
		_ = sqlite3_close(db)
		db = nil
	}
	reason = execute(db, "PRAGMA trusted_schema=OFF")
	if reason != .None { return }
	if writable {
		reason = execute(db, "PRAGMA synchronous=FULL")
		if reason != .None { return }
		reason = execute(db, "PRAGMA fullfsync=ON")
		if reason != .None { return }
	}
	ok = true
	return db, .None
}

// Identity, version and exact structure of the opened file.
@(private)
validate :: proc(s: ^Store) -> Reason {
	if r := expect(s.db, "PRAGMA application_id", APPLICATION_ID, .Foreign); r != .None { return r }
	if r := expect(s.db, "PRAGMA user_version", 1, .Version); r != .None { return r }
	if r := expect(s.db, "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_autoindex_%'", 2, .Corrupt); r != .None { return r }
	meta_sql, rows_sql := string(META_SQL), string(ROWS_SQL)
	exact := []Arg{transmute([]u8)meta_sql, transmute([]u8)rows_sql}
	if r := expect(s.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND (CAST(sql AS BLOB)=?1 OR CAST(sql AS BLOB)=?2)", 2, .Corrupt, exact); r != .None { return r }
	identity := []Arg{i64(s.device), i64(s.inode)}
	return expect(s.db, "SELECT count(*) FROM meta WHERE singleton=1 AND root_device=?1 AND root_inode=?2", 1, .Foreign, identity)
}

// The root path still names the pinned directory and the leaf the pinned file.
bound :: proc(s: ^Store) -> bool {
	buf: [PATH_CAP]u8
	st: posix.stat_t
	if s.root_fd < 0 || len(s.root) >= PATH_CAP { return false }
	copy(buf[:], s.root)
	if posix.lstat(cstring(&buf[0]), &st) != .OK || u64(st.st_dev) != s.device || u64(st.st_ino) != s.inode {
		return false
	}
	if s.db == nil { return true }
	state, inode, _ := leaf_state(s, LEAF)
	return state == 1 && inode == s.file_inode
}

@(private)
attach :: proc(s: ^Store) -> Reason {
	journal, _, _ := leaf_state(s, LEAF + "-journal")
	wal, _, _ := leaf_state(s, LEAF + "-wal")
	shm, _, _ := leaf_state(s, LEAF + "-shm")
	if journal < 0 || wal != 0 || shm != 0 { return .Unsafe }
	state, inode, size := leaf_state(s, LEAF)
	if state == 0 { return .None if journal == 0 else .Unsafe }
	if state < 0 { return .Unsafe }
	if size == 0 { return .Corrupt }
	// A pending journal needs a writer to recover it. A reader never repairs.
	if journal == 1 && !s.writable { return .Busy }
	buf: [PATH_CAP]u8
	path, fits := db_path(&buf, s.root, LEAF)
	if !fits { return .Unsafe }
	db, reason := connect(path, s.writable)
	if reason != .None { return reason }
	s.db, s.file_inode = db, inode
	if !bound(s) { return .Unsafe }
	return validate(s)
}

// Open the store of one definition. No file is created here. On failure the
// store is closed.
open :: proc(s: ^Store, root: string, definition: [32]u8, writable: bool) -> (reason: Reason) {
	s^ = {root = root, definition = definition, writable = writable, root_fd = -1}
	defer if reason != .None { _ = close(s) }
	buf: [PATH_CAP]u8
	if len(root) < 2 || len(root) >= PATH_CAP || root[0] != '/' { return .Unsafe }
	copy(buf[:], root)
	fd := posix.open(cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if fd < 0 { return .Unsafe }
	s.root_fd = i32(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK { return .Unsafe }
	mode := transmute(u16)st.st_mode
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() || mode & 0o7777 != 0o700 { return .Unsafe }
	s.device, s.inode = u64(st.st_dev), u64(st.st_ino)
	return attach(s)
}

// Roll back any open transaction and release every handle.
close :: proc(s: ^Store) -> bool {
	ok := true
	if s.in_tx { ok = rollback(s) }
	if s.db != nil {
		ok = sqlite3_close(s.db) == 0 && ok
		s.db = nil
	}
	if s.root_fd >= 0 {
		ok = posix.close(posix.FD(s.root_fd)) == .OK && ok
		s.root_fd = -1
	}
	return ok
}

@(private)
build_file :: proc(path: cstring, device, inode: u64) -> Reason {
	db, reason := connect(path, true)
	if reason != .None { return reason }
	identity := []Arg{i64(device), i64(inode)}
	statements := [?]cstring{"BEGIN IMMEDIATE", META_SQL, ROWS_SQL, "PRAGMA application_id=1313557570", "PRAGMA user_version=1"}
	for sql in statements {
		if reason = execute(db, sql); reason != .None { break }
	}
	if reason == .None { reason = execute(db, "INSERT INTO meta(singleton,root_device,root_inode) VALUES(1,?1,?2)", identity) }
	if reason == .None { reason = execute(db, "COMMIT") }
	if sqlite3_close(db) != 0 && reason == .None { reason = .Storage }
	return reason
}

// Publish a complete empty store by an exclusive rename, so no partial file is
// ever visible under the fixed name. A lost race opens the winner's file.
create :: proc(s: ^Store) -> Reason {
	if !s.writable || s.root_fd < 0 { return .Storage }
	if s.db != nil { return .None }
	if !bound(s) { return .Unsafe }
	temp_bytes: [64]u8
	prefix := ".loop-baseline.tmp-"
	n := copy(temp_bytes[:], prefix)
	word := rand.uint64(crypto.random_generator())
	digits := "0123456789abcdef"
	for i in 0 ..< 16 { temp_bytes[n + i] = digits[int(word >> uint(4 * i)) & 15] }
	temp := string(temp_bytes[:n + 16])
	name_buf, leaf_buf: [64]u8
	name := leaf_name(&name_buf, temp)
	fd := lb_openat(s.root_fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, i32(0o600))
	if fd < 0 { return .Storage }
	published := false
	defer if !published { _ = lb_unlinkat(s.root_fd, name, 0) }
	private := lb_fchmod(fd, 0o600) == 0
	if posix.close(posix.FD(fd)) != .OK || !private { return .Storage }
	buf: [PATH_CAP]u8
	path, fits := db_path(&buf, s.root, temp)
	if !fits { return .Unsafe }
	if r := build_file(path, s.device, s.inode); r != .None { return r }
	if lb_rename_excl(s.root_fd, name, s.root_fd, leaf_name(&leaf_buf, LEAF), RENAME_EXCL) != 0 {
		if posix.errno() != .EEXIST { return .Storage }
	} else {
		published = true
		if posix.fsync(posix.FD(s.root_fd)) != .OK { return .Uncertain }
	}
	if r := attach(s); r != .None { return r }
	return .None if s.db != nil else .Storage
}

// Read the row of this definition into a caller-owned value. No file and no
// row both give the never-written row. Damage gives a refusal.
read :: proc(s: ^Store, out: ^lb.Row) -> (reason: Reason) {
	out^ = {}
	defer if reason != .None { out^ = {} }
	if s.db == nil { return .None }
	if !bound(s) { return .Unsafe }
	key := s.definition
	stmt: rawptr
	stmt, reason = prepare(s.db, "SELECT generation, present, payload, digest FROM baselines WHERE definition=?1", []Arg{key[:]})
	if reason != .None { return }
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == DONE { return .None }
	if rc != ROW { return sql_reason(rc) }
	if sqlite3_column_type(stmt, 0) != INTEGER || sqlite3_column_type(stmt, 1) != INTEGER ||
	   sqlite3_column_type(stmt, 2) != BLOB || sqlite3_column_type(stmt, 3) != BLOB {
		return .Corrupt
	}
	generation := sqlite3_column_int64(stmt, 0)
	present := sqlite3_column_int64(stmt, 1)
	length := int(sqlite3_column_bytes(stmt, 2))
	if generation < 1 || present < 0 || present > 1 || length < 0 || length > PAYLOAD_MAX ||
	   sqlite3_column_bytes(stmt, 3) != 32 {
		return .Corrupt
	}
	payload: [PAYLOAD_MAX]u8
	if length > 0 { copy(payload[:length], ([^]u8)(sqlite3_column_blob(stmt, 2))[:length]) }
	digest: [32]u8
	copy(digest[:], ([^]u8)(sqlite3_column_blob(stmt, 3))[:32])
	if rc = sqlite3_step(stmt); rc != DONE { return .Corrupt }
	if digest != row_digest(s.definition, u64(generation), present == 1, payload[:length]) { return .Corrupt }
	out.generation = u64(generation)
	out.present = present == 1
	if !out.present { return .None if length == 0 else .Corrupt }
	if !decode_payload(payload[:length], out) || out.evidence.contract.definition != s.definition { return .Corrupt }
	return .None
}

begin :: proc(s: ^Store) -> Reason {
	if s.db == nil || !s.writable || s.in_tx { return .Storage }
	reason := execute(s.db, "BEGIN IMMEDIATE")
	s.in_tx = reason == .None
	return reason
}

rollback :: proc(s: ^Store) -> bool {
	if !s.in_tx { return true }
	s.in_tx = false
	return execute(s.db, "ROLLBACK") == .None
}

// Stage one conditional change inside the transaction. changed is the row
// count the database reports.
stage :: proc(s: ^Store, expected: u64, next: ^lb.Row) -> (changed: int, reason: Reason) {
	if !s.in_tx || next == nil || next.generation < 1 || next.generation > lb.MAX_GENERATION || expected >= next.generation {
		return 0, .Storage
	}
	payload: [PAYLOAD_MAX]u8
	length := encode_payload(next, &payload) if next.present else 0
	digest := row_digest(s.definition, next.generation, next.present, payload[:length])
	key := s.definition
	present := i64(1) if next.present else i64(0)
	if expected == 0 {
		args := []Arg{key[:], i64(next.generation), present, payload[:length], digest[:]}
		reason = execute(s.db, "INSERT OR IGNORE INTO baselines(definition,generation,present,payload,digest) VALUES(?1,?2,?3,?4,?5)", args)
	} else {
		args := []Arg{key[:], i64(next.generation), present, payload[:length], digest[:], i64(expected)}
		reason = execute(s.db, "UPDATE baselines SET generation=?2, present=?3, payload=?4, digest=?5 WHERE definition=?1 AND generation=?6", args)
	}
	if reason != .None { return 0, reason }
	return int(sqlite3_changes(s.db)), .None
}

// A busy commit leaves the transaction open and changes nothing. Any other
// failure has an unknown outcome and the caller must reopen before a retry.
commit :: proc(s: ^Store) -> Reason {
	if !s.in_tx { return .Storage }
	reason := execute(s.db, "COMMIT")
	if reason == .None {
		s.in_tx = false
		return .None
	}
	undone := rollback(s)
	if reason == .Busy && undone { return .Busy }
	return .Uncertain
}
