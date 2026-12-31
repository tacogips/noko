#+build darwin
package reconcilestore

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"

foreign import reconcile_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign reconcile_sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	@(private)
	sqlite3_errmsg :: proc "c" (db: rawptr) -> cstring ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

// The message of a write refused because another local writer holds the store.
// Nothing was written, so a caller may try again.
OWNER_BUSY :: "work store owner is busy"

@(private)
OPEN_READONLY :: i32(0x1)
@(private)
OPEN_READWRITE :: i32(0x2)
@(private)
OPEN_URI :: i32(0x40)
@(private)
OPEN_NOFOLLOW :: i32(0x01000000)
@(private)
STEP_ROW :: i32(100)
@(private)
STEP_DONE :: i32(101)
@(private)
COLUMN_INTEGER :: i32(1)
@(private)
COLUMN_TEXT :: i32(3)
@(private)
BUSY_MS :: i32(5000)

@(private)
Arg :: union {
	i64,
	string,
}

// One connection. failed keeps the first engine diagnostic, copied out before
// any rollback replaces it.
@(private)
Db :: struct {
	handle:    rawptr,
	allocator: mem.Allocator,
	failed:    string,
}

@(private)
db_note :: proc(db: ^Db) {
	if db.failed != "" || db.handle == nil {return}
	db.failed = strings.concatenate({"work store error: ", string(sqlite3_errmsg(db.handle))}, db.allocator)
}

@(private)
db_message :: proc(db: ^Db) -> string {
	return db.failed if db.failed != "" else "work store error: unexpected row shape"
}

@(private)
prepare :: proc(db: ^Db, sql: cstring, args: []Arg) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil) != 0 || stmt == nil {
		db_note(db)
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, false
	}
	transient := rawptr(uintptr(max(uint)))
	empty: u8
	for arg, i in args {
		rc: i32 = 1
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case string:
			if len(v) > int(max(i32)) {_ = sqlite3_finalize(stmt); return nil, false}
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_text(stmt, i32(i + 1), data, i32(len(v)), transient)
		}
		if rc != 0 {
			db_note(db)
			_ = sqlite3_finalize(stmt)
			return nil, false
		}
	}
	return stmt, true
}

// Runs one statement to completion. A non-negative want is the exact number of
// changed rows.
@(private)
run :: proc(db: ^Db, sql: cstring, args: []Arg = nil, want: i32 = -1) -> bool {
	stmt := prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	for rc == STEP_ROW {rc = sqlite3_step(stmt)}
	if rc != STEP_DONE {db_note(db)}
	changed := sqlite3_changes(db.handle)
	finalized := sqlite3_finalize(stmt)
	return rc == STEP_DONE && finalized == 0 && (want < 0 || changed == want)
}

// A copy of one TEXT column. Any other stored type is refused.
@(private)
column_string :: proc(db: ^Db, stmt: rawptr, col: i32) -> (value: string, ok: bool) {
	if sqlite3_column_type(stmt, col) != COLUMN_TEXT {return "", false}
	data := cast([^]u8)sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil {return "", false}
	out, err := strings.clone(string(data[:n]), db.allocator)
	return out, err == nil
}

@(private)
column_integer :: proc(stmt: rawptr, col: i32) -> (value: i64, ok: bool) {
	if sqlite3_column_type(stmt, col) != COLUMN_INTEGER {return 0, false}
	return sqlite3_column_int64(stmt, col), true
}

// Exactly one TEXT value.
@(private)
one_text :: proc(db: ^Db, sql: cstring, args: []Arg = nil) -> (out_result: string, success: bool) {
	stmt := prepare(db, sql, args) or_return
	finalized := false
	defer if !finalized {_ = sqlite3_finalize(stmt)}
	rc := sqlite3_step(stmt)
	if rc != STEP_ROW {
		if rc != STEP_DONE {db_note(db)}
		return "", false
	}
	value := column_string(db, stmt, 0) or_return
	rc = sqlite3_step(stmt)
	close := sqlite3_finalize(stmt)
	finalized = true
	if close != 0 || (rc != STEP_DONE && rc != STEP_ROW) {db_note(db)}
	if close != 0 || rc != STEP_DONE {return "", false}
	return value, true
}

@(private)
one_integer :: proc(db: ^Db, sql: cstring, args: []Arg = nil) -> (out_result: i64, success: bool) {
	stmt := prepare(db, sql, args) or_return
	finalized := false
	defer if !finalized {_ = sqlite3_finalize(stmt)}
	rc := sqlite3_step(stmt)
	if rc != STEP_ROW {
		if rc != STEP_DONE {db_note(db)}
		return 0, false
	}
	value := column_integer(stmt, 0) or_return
	rc = sqlite3_step(stmt)
	close := sqlite3_finalize(stmt)
	finalized = true
	if close != 0 || (rc != STEP_DONE && rc != STEP_ROW) {db_note(db)}
	if close != 0 || rc != STEP_DONE {return 0, false}
	return value, true
}

// The first column of every row, all TEXT.
@(private)
text_rows :: proc(db: ^Db, sql: cstring, args: []Arg = nil, limit := max(int)) -> (out_result: []string, success: bool) {
	stmt := prepare(db, sql, args) or_return
	finalized := false
	defer if !finalized {_ = sqlite3_finalize(stmt)}
	list, allocation := make([dynamic]string, db.allocator)
	if allocation != nil {return nil, false}
	defer delete(list)
	for {
		rc := sqlite3_step(stmt)
		if rc == STEP_DONE {break}
		if rc != STEP_ROW {db_note(db); return nil, false}
		if len(list) >= limit {return nil, false}
		value := column_string(db, stmt, 0) or_return
		if count, err := append(&list, value); count != 1 || err != nil {return nil, false}
	}
	close := sqlite3_finalize(stmt)
	finalized = true
	if close != 0 {db_note(db); return nil, false}
	rows, err := slice.clone(list[:], db.allocator)
	if err != nil || len(rows) != len(list) {return nil, false}
	return rows, true
}

@(private)
has_table :: proc(db: ^Db, name: string) -> (present: bool, ok: bool) {
	n := one_integer(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1", {name}) or_return
	return n == 1, true
}

// The database named in its private parent directory, pinned by identity.
@(private)
Located :: struct {
	directory:             i32,
	device, directory_ino: u64,
	file_ino:              u64,
	has_log:               bool, // a write-ahead log or rollback journal exists
}

@(private)
entry_present :: proc(directory: i32, leaf, suffix: string, allocator: mem.Allocator) -> (present, ok: bool) {
	joined, join_error := strings.concatenate({leaf, suffix}, allocator)
	if join_error != nil {return}
	name, allocation := strings.clone_to_cstring(joined, allocator)
	if allocation != nil {return}
	st: posix.stat_t
	return posix.fstatat(posix.FD(directory), name, &st, {.SYMLINK_NOFOLLOW}) == .OK || local_errno()^ != ENOENT, true
}

@(private)
locate :: proc(database: string, allocator: mem.Allocator) -> (out: Located, status: Lookup) {
	slash := strings.last_index_byte(database, '/')
	if slash <= 0 {return {}, .Refused}
	leaf := database[slash + 1:]
	directory := open_directory(database[:slash]) or_return
	keep := false
	defer if !keep {posix.close(posix.FD(directory))}
	name, allocation := strings.clone_to_cstring(leaf, allocator)
	if allocation != nil {return {}, .Refused}
	file: posix.stat_t
	if posix.fstatat(posix.FD(directory), name, &file, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, .Absent if local_errno()^ == ENOENT else .Refused
	}
	parent: posix.stat_t
	if posix.fstat(posix.FD(directory), &parent) != .OK {return {}, .Refused}
	uid := u32(posix.geteuid())
	if mode_of(&file) & TYPE_MASK != TYPE_REGULAR || u32(file.st_uid) != uid || u64(file.st_nlink) != 1 || mode_of(&file) & 0o022 != 0 {
		return {}, .Refused
	}
	if u32(parent.st_uid) != uid || mode_of(&parent) & 0o077 != 0 {return {}, .Refused}
	wal, wal_ok := entry_present(directory, leaf, "-wal", allocator)
	journal, journal_ok := entry_present(directory, leaf, "-journal", allocator)
	if !wal_ok || !journal_ok {return {}, .Refused}
	out = {
		directory = directory,
		device = u64(parent.st_dev),
		directory_ino = u64(parent.st_ino),
		file_ino = u64(file.st_ino),
		has_log = wal || journal,
	}
	keep = true
	return out, .Found
}

// The name still denotes the pinned file.
@(private)
same_file :: proc(database: string, located: Located, allocator: mem.Allocator) -> bool {
	name, allocation := strings.clone_to_cstring(database, allocator)
	if allocation != nil {return false}
	st: posix.stat_t
	return posix.lstat(name, &st) == .OK && u64(st.st_ino) == located.file_ino && u64(st.st_dev) == located.device
}

// A file URI that forbids every write and sidecar creation.
@(private)
immutable_uri :: proc(database: string, allocator: mem.Allocator) -> string {
	hex, prefix, suffix := "0123456789ABCDEF", "file:", "?immutable=1"
	count := len(prefix) + len(suffix)
	if len(database) > (max(int) - count) / 3 {return ""}
	for i in 0 ..< len(database) {
		c := database[i]
		count += 3 if c == '%' || c == '?' || c == '#' else 1
	}
	bytes, allocation := make([]u8, count, allocator)
	if allocation != nil {return ""}
	at := copy(bytes, prefix)
	for i in 0 ..< len(database) {
		c := database[i]
		if c == '%' || c == '?' || c == '#' {
			bytes[at], bytes[at + 1], bytes[at + 2] = '%', hex[c >> 4], hex[c & 15]
			at += 3
		} else {
			bytes[at] = c
			at += 1
		}
	}
	copy(bytes[at:], suffix)
	return string(bytes)
}

@(private)
db_open :: proc(db: ^Db, name: string, flags: i32) -> bool {
	if name == "" {return false}
	target, allocation := strings.clone_to_cstring(name, db.allocator)
	if allocation != nil {return false}
	if sqlite3_open_v2(target, &db.handle, flags, nil) != 0 {
		db_note(db)
		return false
	}
	return sqlite3_busy_timeout(db.handle, BUSY_MS) == 0 && run(db, "PRAGMA trusted_schema=OFF")
}

@(private)
db_close :: proc(db: ^Db) {
	if db.handle != nil {_ = sqlite3_close(db.handle)}
	db.handle = nil
}

// Work generations whose work tables are identical.
@(private)
generation_message :: proc(db: ^Db) -> string {
	generation, ok := one_integer(db, "PRAGMA user_version")
	if !ok {return db_message(db)}
	if generation < 13 || generation > 15 {return "incompatible work store schema generation"}
	return ""
}
