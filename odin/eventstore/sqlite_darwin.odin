#+build darwin
package eventstore

// Private SQLite primitives over Hako's pinned amalgamation archive, produced
// by the locked mise task build:hako-sqlite. The system libsqlite3 is never
// linked. Every column is copied before the statement steps or finalizes.

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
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
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	@(private)
	sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
	@(private)
	sqlite3_libversion_number :: proc "c" () -> i32 ---
	@(private)
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
@(private)
SQLITE_NOMEM :: 7
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_FULL :: 13
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_PRIMARY_MASK :: 255
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0
@(private)
APPLICATION_ID :: 0x4e4b4556

@(private)
sql_error :: proc(rc: i32) -> Error {
	switch rc & SQLITE_PRIMARY_MASK {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_FULL:
		return .Full
	case SQLITE_NOMEM:
		return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	case:
		return .Storage
	}
}

@(private)
sql_prepare :: proc(db: rawptr, sql: cstring) -> (rawptr, Error) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	return stmt, sql_error(rc)
}

@(private)
sql_finish :: proc(stmt: rawptr) -> Error {
	return sql_error(sqlite3_finalize(stmt))
}

@(private)
sql_bind_int :: proc(stmt: rawptr, index: i32, value: i64) -> Error {
	return sql_error(sqlite3_bind_int64(stmt, index, value))
}

@(private)
sql_bind_text :: proc(stmt: rawptr, index: i32, value: string) -> Error {
	if len(value) > 4096 {
		return .Invalid_Input
	}
	empty: u8
	data := raw_data(value)
	if len(value) == 0 {
		data = &empty
	}
	// SQLITE_TRANSIENT copies the bytes before returning.
	return sql_error(sqlite3_bind_text(stmt, index, data, i32(len(value)), rawptr(uintptr(max(uint)))))
}

@(private)
sql_bind_blob :: proc(stmt: rawptr, index: i32, value: []u8) -> Error {
	if len(value) > 1024 * 1024 {
		return .Invalid_Input
	}
	empty: u8
	data := raw_data(value)
	if len(value) == 0 {
		data = &empty
	}
	return sql_error(sqlite3_bind_blob(stmt, index, data, i32(len(value)), rawptr(uintptr(max(uint)))))
}

// Execute one fixed statement with no parameters and surface finalize failures.
@(private)
sql_execute :: proc(db: rawptr, sql: cstring) -> Error {
	stmt, err := sql_prepare(db, sql)
	if err != .None {
		return err
	}
	rc := sqlite3_step(stmt)
	fin := sql_finish(stmt)
	if rc == SQLITE_ROW {
		return .Storage
	}
	if rc != SQLITE_DONE {
		return sql_error(rc)
	}
	return fin
}

// Prepare, bind up to four integers and text parameters in order, step once
// to completion and require exactly `want` changed rows.
@(private)
Arg :: union {
	i64,
	string,
	[]u8,
}

@(private)
sql_bind_all :: proc(stmt: rawptr, args: []Arg) -> Error {
	for a, i in args {
		idx := i32(i + 1)
		err: Error
		switch v in a {
		case i64:
			err = sql_bind_int(stmt, idx, v)
		case string:
			err = sql_bind_text(stmt, idx, v)
		case []u8:
			err = sql_bind_blob(stmt, idx, v)
		}
		if err != .None {
			return err
		}
	}
	return .None
}

@(private)
sql_write :: proc(db: rawptr, sql: cstring, args: []Arg, want: i32) -> Error {
	stmt, err := sql_prepare(db, sql)
	if err != .None {
		return err
	}
	if berr := sql_bind_all(stmt, args); berr != .None {
		_ = sql_finish(stmt)
		return berr
	}
	rc := sqlite3_step(stmt)
	changed := sqlite3_changes(db)
	fin := sql_finish(stmt)
	if rc != SQLITE_DONE {
		if rc == SQLITE_ROW {
			return .Storage
		}
		return sql_error(rc)
	}
	if fin != .None {
		return fin
	}
	if changed != want {
		return .Conflict
	}
	return .None
}

// One integer from the first column of the first row. Missing row is
// found=false. More than one row, or a non-integer column, is corruption.
@(private)
sql_int :: proc(db: rawptr, sql: cstring, args: []Arg) -> (value: i64, found: bool, err: Error) {
	stmt, perr := sql_prepare(db, sql)
	if perr != .None {
		return 0, false, perr
	}
	defer _ = sql_finish(stmt)
	if berr := sql_bind_all(stmt, args); berr != .None {
		return 0, false, berr
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return 0, false, .None
	}
	if rc != SQLITE_ROW {
		return 0, false, sql_error(rc)
	}
	if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER {
		return 0, false, .Corrupt
	}
	value = sqlite3_column_int64(stmt, 0)
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0, false, .Corrupt
	}
	return value, true, .None
}

// A scalar that must equal `expected`. Used for pragmas and invariants.
@(private)
sql_expect :: proc(db: rawptr, sql: cstring, expected: i64) -> Error {
	v, found, err := sql_int(db, sql, nil)
	if err != .None {
		return err
	}
	if !found || v != expected {
		return .Corrupt
	}
	return .None
}

@(private)
column_text :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return 0, false
	}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > len(out) || (n > 0 && data == nil) {
		return 0, false
	}
	if n > 0 {
		copy(out[:n], ([^]u8)(data)[:n])
	}
	return n, true
}

@(private)
column_blob :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_BLOB {
		return 0, false
	}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > len(out) {
		return 0, false
	}
	if n > 0 {
		copy(out[:n], ([^]u8)(sqlite3_column_blob(stmt, col))[:n])
	}
	return n, true
}

@(private)
column_is_int :: proc(stmt: rawptr, col: i32) -> bool {
	return sqlite3_column_type(stmt, col) == SQLITE_INTEGER
}

// Fixed schema, one statement per entry.
@(private)
SCHEMA := [?]cstring {
	"CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), instance TEXT NOT NULL CHECK(length(instance) BETWEEN 1 AND 64), version INTEGER NOT NULL CHECK(version=1), next_row INTEGER NOT NULL CHECK(next_row>=1), next_generation INTEGER NOT NULL CHECK(next_generation>=1)) STRICT",
	"CREATE TABLE sources (source TEXT PRIMARY KEY CHECK(length(source) BETWEEN 1 AND 64), cursor INTEGER NOT NULL CHECK(cursor>=0)) STRICT",
	"CREATE TABLE events (row_id INTEGER PRIMARY KEY, source TEXT NOT NULL, event_id TEXT NOT NULL CHECK(length(event_id) BETWEEN 1 AND 64), position INTEGER NOT NULL CHECK(position>0), payload BLOB NOT NULL CHECK(length(payload)<=32768), binding TEXT NOT NULL, token TEXT NOT NULL UNIQUE CHECK(length(token)=32), phase INTEGER NOT NULL CHECK(phase BETWEEN 0 AND 3), published INTEGER NOT NULL CHECK(published IN (0,1)), generation INTEGER NOT NULL CHECK(generation>=0), UNIQUE(source,event_id), UNIQUE(source,position), FOREIGN KEY(source) REFERENCES sources(source)) STRICT",
	"CREATE TABLE receipts (receipt_id INTEGER PRIMARY KEY, row_id INTEGER NOT NULL UNIQUE, FOREIGN KEY(row_id) REFERENCES events(row_id)) STRICT",
}

// Additive table created in the first accepted occurrence transaction. Old
// ledgers never contain it and keep opening.
@(private)
BINDING_SCHEMA :: "CREATE TABLE source_bindings (source TEXT PRIMARY KEY CHECK(length(source) BETWEEN 1 AND 64), routine TEXT NOT NULL UNIQUE CHECK(length(routine) BETWEEN 1 AND 56), FOREIGN KEY(source) REFERENCES sources(source)) STRICT"

// Invariants checked on every open, each as a count that must be zero.
@(private)
INVARIANTS := [?]cstring {
	// Every cursor equals its contiguous confirmed prefix.
	"SELECT count(*) FROM sources s WHERE s.cursor != (SELECT count(*) FROM events e WHERE e.source=s.source AND e.phase=3) OR s.cursor != coalesce((SELECT max(position) FROM events e WHERE e.source=s.source AND e.phase=3),0)",
	// Confirmed exactly when a receipt exists.
	"SELECT count(*) FROM events e WHERE (e.phase=3) != (EXISTS (SELECT 1 FROM receipts r WHERE r.row_id=e.row_id))",
	// At most one unsettled row per source, and it sits right after the cursor.
	"SELECT count(*) FROM (SELECT source FROM events WHERE phase<3 GROUP BY source HAVING count(*)>1)",
	"SELECT count(*) FROM events e JOIN sources s ON s.source=e.source WHERE e.phase<3 AND e.position != s.cursor+1",
	// Success markers belong only to issued or confirmed rows.
	"SELECT count(*) FROM events WHERE published=1 AND phase NOT IN (1,3)",
	"SELECT count(*) FROM events WHERE phase=0 AND generation != 0",
	"SELECT count(*) FROM events WHERE phase IN (1,2,3) AND generation = 0",
}

// Opens the database file at an absolute path validated by the caller. The
// file must already exist, so nothing is created here.
@(private)
sql_open :: proc(path: cstring, read_only: bool) -> (rawptr, Error) {
	if sqlite3_libversion_number() < 3037000 {
		return nil, .Corrupt
	}
	db: rawptr
	flags: i32 = SQLITE_OPEN_READONLY if read_only else SQLITE_OPEN_READWRITE
	if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
		if db != nil {
			_ = sqlite3_close(db)
		}
		return nil, .Storage
	}
	ok := false
	defer if !ok {
		_ = sqlite3_close(db)
	}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 {
			return nil, .Storage
		}
	}
	defensive: i32
	if sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 {
		return nil, .Storage
	}
	_ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
	settings := [?]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF"}
	for s in settings {
		if sql_execute(db, s) != .None {
			return nil, .Storage
		}
	}
	// busy_timeout returns one row with the new value, so it needs the checked read.
	if sql_expect(db, "PRAGMA busy_timeout=0", 0) != .None {
		return nil, .Storage
	}
	if !read_only {
		for s in ([?]cstring{"PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
			if sql_execute(db, s) != .None {
				return nil, .Storage
			}
		}
		if sql_expect(db, "PRAGMA synchronous", 2) != .None || sql_expect(db, "PRAGMA fullfsync", 1) != .None {
			return nil, .Corrupt
		}
	} else if sql_execute(db, "PRAGMA query_only=ON") != .None {
		return nil, .Storage
	}
	if sql_expect(db, "PRAGMA foreign_keys", 1) != .None || sql_expect(db, "PRAGMA trusted_schema", 0) != .None {
		return nil, .Corrupt
	}
	ok = true
	return db, .None
}

// Identity and structure of the opened database. Counts must match exactly, so
// a foreign or altered file cannot authorize this store.
@(private)
sql_validate :: proc(db: rawptr, instance_buf: []u8, authority: ^[16]u8) -> (instance_len: int, err: Error) {
	if e := sql_expect(db, "PRAGMA application_id", APPLICATION_ID); e != .None {
		return 0, e
	}
	if e := sql_expect(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','sources','events','receipts')", 4); e != .None {
		return 0, e
	}
	if e := sql_expect(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','sources','events','receipts','source_bindings'))", 0); e != .None {
		return 0, e
	}
	// The additive binding table is optional. When present it must be exact.
	bound_tables, _, berr := sql_int(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='source_bindings'", nil)
	if berr != .None || bound_tables < 0 || bound_tables > 1 {
		return 0, .Corrupt
	}
	if bound_tables == 1 {
		exact, _, xerr := sql_int(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='source_bindings' AND sql=?1", []Arg{BINDING_SCHEMA})
		if xerr != .None || exact != 1 {
			return 0, .Corrupt
		}
		if e := sql_expect(db, "SELECT count(*) FROM source_bindings b WHERE NOT EXISTS (SELECT 1 FROM sources s WHERE s.source=b.source)", 0); e != .None {
			return 0, e
		}
	}
	stmt, perr := sql_prepare(db, "SELECT authority, instance, version, next_row, next_generation FROM meta WHERE singleton=1")
	if perr != .None {
		return 0, .Corrupt
	}
	defer _ = sql_finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return 0, .Corrupt
	}
	n, ok := column_blob(stmt, 0, authority[:])
	if !ok || n != 16 {
		return 0, .Corrupt
	}
	instance_len, ok = column_text(stmt, 1, instance_buf)
	if !ok || instance_len == 0 || !column_is_int(stmt, 2) || !column_is_int(stmt, 3) || !column_is_int(stmt, 4) {
		return 0, .Corrupt
	}
	if sqlite3_column_int64(stmt, 2) != 1 || sqlite3_column_int64(stmt, 3) < 1 || sqlite3_column_int64(stmt, 4) < 1 {
		return 0, .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	for q in INVARIANTS {
		if e := sql_expect(db, q, 0); e != .None {
			return 0, e
		}
	}
	return instance_len, .None
}
