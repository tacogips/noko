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
	@(private)
	sqlite3_get_autocommit :: proc "c" (db: rawptr) -> i32 ---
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
	when EVENTSTORE_FAULTS {
		scan_probe_read(sql)
	}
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

// Version 1 invariants checked on every open, each a count that must be zero.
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

// Presence of the additive hook tables: none of them, or exactly all five.
@(private)
Shape :: enum u8 {
	Plain,
	Hook,
}

@(private)
HOOK_SCHEMA := [?]cstring {
	"CREATE TABLE hook_sources (source TEXT PRIMARY KEY CHECK(length(source) BETWEEN 1 AND 64), scope TEXT NOT NULL CHECK(length(scope) BETWEEN 1 AND 64), profile INTEGER NOT NULL CHECK(profile IN (0,1)), fingerprint BLOB NOT NULL UNIQUE CHECK(length(fingerprint)=32), UNIQUE(scope,profile)) STRICT",
	"CREATE TABLE hook_intake (seq INTEGER PRIMARY KEY CHECK(seq>=1), source TEXT NOT NULL, kind TEXT NOT NULL CHECK(length(kind) BETWEEN 1 AND 64), outcome INTEGER NOT NULL CHECK(outcome IN (0,1)), digest BLOB NOT NULL CHECK(length(digest)=32), recorded INTEGER NOT NULL, relay_id TEXT NOT NULL CHECK(length(relay_id)=64), row_id INTEGER UNIQUE, CHECK((outcome=0)=(row_id IS NOT NULL)), UNIQUE(source,relay_id), FOREIGN KEY(source) REFERENCES hook_sources(source), FOREIGN KEY(row_id) REFERENCES events(row_id)) STRICT",
	"CREATE TABLE hook_keys (source TEXT NOT NULL, replay_key TEXT NOT NULL CHECK(length(replay_key) BETWEEN 1 AND 64), role INTEGER NOT NULL CHECK(role IN (0,1)), seq INTEGER NOT NULL, PRIMARY KEY(source,replay_key), FOREIGN KEY(source) REFERENCES hook_sources(source), FOREIGN KEY(seq) REFERENCES hook_intake(seq)) STRICT",
	"CREATE TABLE hook_dead (seq INTEGER PRIMARY KEY, reason TEXT NOT NULL CHECK(reason='unsupported_kind'), relay_id TEXT NOT NULL CHECK(length(relay_id)=64), FOREIGN KEY(seq) REFERENCES hook_intake(seq)) STRICT",
	"CREATE TABLE hook_state (singleton INTEGER PRIMARY KEY CHECK(singleton=1), checkpoint INTEGER NOT NULL CHECK(checkpoint>=0), key_quota INTEGER NOT NULL CHECK(key_quota BETWEEN 1 AND 1048576), outcome_quota INTEGER NOT NULL CHECK(outcome_quota BETWEEN 1 AND 1048576)) STRICT",
}

// The intake rows without exactly one original key. The keys are grouped once
// and the two sets compared, so no intake row scans the keys on its own.
@(private)
ORIGINAL_KEY_INVARIANT :: "SELECT count(*) FROM (SELECT seq FROM hook_intake EXCEPT SELECT seq FROM hook_keys WHERE role=0 GROUP BY seq HAVING count(*)=1)"

// Hook invariants, each a count that must be zero. They run whenever the hook
// tables exist, read only or writable. Checkpoint equality is separate, because
// a lagging checkpoint is stale and not corrupt.
@(private)
HOOK_INVARIANTS := [?]cstring {
	// Every key points to an intake row of the same registered source.
	"SELECT count(*) FROM hook_keys k WHERE NOT EXISTS (SELECT 1 FROM hook_intake i WHERE i.seq=k.seq AND i.source=k.source) OR NOT EXISTS (SELECT 1 FROM hook_sources s WHERE s.source=k.source)",
	"SELECT count(*) FROM hook_intake i WHERE NOT EXISTS (SELECT 1 FROM hook_sources s WHERE s.source=i.source)",
	// Every intake row has exactly one original key, its stable receipt role.
	ORIGINAL_KEY_INVARIANT,
	// A pending intake row matches one unsettled or confirmed event.
	"SELECT count(*) FROM hook_intake i WHERE i.outcome=0 AND (i.row_id IS NULL OR NOT EXISTS (SELECT 1 FROM events e WHERE e.row_id=i.row_id AND e.source=i.source AND e.event_id=i.relay_id AND e.phase BETWEEN 0 AND 3))",
	// Every event of a registered source belongs to exactly one pending intake row.
	"SELECT count(*) FROM events e WHERE e.source IN (SELECT source FROM hook_sources) AND (SELECT count(*) FROM hook_intake i WHERE i.row_id=e.row_id AND i.outcome=0) != 1",
	// A dead letter has one dead row, no event and no body.
	"SELECT count(*) FROM hook_intake i WHERE i.outcome=1 AND (i.row_id IS NOT NULL OR NOT EXISTS (SELECT 1 FROM hook_dead d WHERE d.seq=i.seq AND d.relay_id=i.relay_id) OR EXISTS (SELECT 1 FROM events e WHERE e.source=i.source AND e.event_id=i.relay_id))",
	"SELECT count(*) FROM hook_dead d WHERE NOT EXISTS (SELECT 1 FROM hook_intake i WHERE i.seq=d.seq AND i.outcome=1)",
	// The intake sequence is contiguous from 1.
	"SELECT (SELECT count(*) FROM hook_intake) != coalesce((SELECT max(seq) FROM hook_intake),0)",
	// Counts stay within the quotas.
	"SELECT (SELECT count(*) FROM hook_keys) > key_quota OR (SELECT count(*) FROM hook_intake) > outcome_quota FROM hook_state",
	// The checkpoint is never ahead of the stored evidence.
	"SELECT checkpoint > (SELECT count(*) FROM hook_intake) FROM hook_state",
}

// Invariants of the occurrence binding table, each a count that must be zero. A
// binding names a live source, maps exactly to its routine and carries a
// nonempty occurrence history whose keys rise with the position.
@(private)
BINDING_INVARIANTS := [?]cstring {
	"SELECT count(*) FROM source_bindings b WHERE NOT EXISTS (SELECT 1 FROM sources s WHERE s.source=b.source)",
	"SELECT count(*) FROM source_bindings WHERE source != 'routine.' || routine",
	"SELECT count(*) FROM source_bindings b WHERE NOT EXISTS (SELECT 1 FROM events e WHERE e.source=b.source)",
	"SELECT count(*) FROM events e JOIN source_bindings b ON b.source=e.source WHERE e.event_id NOT GLOB 'at.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z'",
	"SELECT count(*) FROM events a JOIN events b ON b.source=a.source AND b.position>a.position AND b.event_id<=a.event_id WHERE a.source IN (SELECT source FROM source_bindings)",
}

// Number of the given fixed tables stored with exactly their fixed definition.
@(private)
schema_exact :: proc(db: rawptr, statements: []cstring) -> (count: i64, err: Error) {
	for statement in statements {
		v, found, e := sql_int(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND sql=?1", []Arg{string(statement)})
		if e != .None || !found {
			return 0, .Corrupt if e == .None else e
		}
		count += v
	}
	return count, .None
}

// The catalog holds exactly `tables` objects besides the implicit indexes of
// table constraints. Anything extra, substituted or partial fails.
@(private)
schema_closed :: proc(db: rawptr, tables: i64) -> Error {
	return sql_expect(db, "SELECT count(*) FROM sqlite_master WHERE NOT (type='index' AND sql IS NULL)", tables)
}

// The hook tables are absent or all present with exact definitions.
@(private)
sql_hook_shape :: proc(db: rawptr) -> (shape: Shape, err: Error) {
	count, e := schema_exact(db, HOOK_SCHEMA[:])
	if e != .None {
		return .Plain, e
	}
	switch count {
	case 0:
		return .Plain, .None
	case len(HOOK_SCHEMA):
		return .Hook, .None
	}
	return .Plain, .Corrupt
}

// Contents of the hook tables after their definitions passed.
@(private)
sql_validate_hook :: proc(db: rawptr, budget := Budget{}) -> Error {
	if e := sql_expect(db, "SELECT count(*) FROM hook_state", 1); e != .None {
		return e
	}
	for q in HOOK_INVARIANTS {
		if e := read_halted(budget); e != .None {
			return e
		}
		if e := sql_expect(db, q, 0); e != .None {
			return e
		}
	}
	return .None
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

// Identity and structure of an opened version 1 database. The catalog is the
// base schema, optionally the exact binding table and optionally all hook
// tables. Nothing else passes, so a foreign or altered file cannot authorize
// this store.
@(private)
sql_validate :: proc(db: rawptr, instance_buf: []u8, authority: ^[16]u8, budget := Budget{}) -> (instance_len: int, shape: Shape, err: Error) {
	if e := sql_expect(db, "PRAGMA application_id", APPLICATION_ID); e != .None {
		return 0, .Plain, e
	}
	base, serr := schema_exact(db, SCHEMA[:])
	if serr != .None {
		return 0, .Plain, serr
	}
	if base != len(SCHEMA) {
		return 0, .Plain, .Corrupt
	}
	binding := [?]cstring{BINDING_SCHEMA}
	bound_tables, berr := schema_exact(db, binding[:])
	if berr != .None {
		return 0, .Plain, berr
	}
	hooks, herr := sql_hook_shape(db)
	if herr != .None {
		return 0, .Plain, herr
	}
	hook_tables: i64 = len(HOOK_SCHEMA) if hooks == .Hook else 0
	if e := schema_closed(db, base + bound_tables + hook_tables); e != .None {
		return 0, .Plain, e
	}
	if bound_tables == 1 {
		for q in BINDING_INVARIANTS {
			if e := read_halted(budget); e != .None {
				return 0, .Plain, e
			}
			if e := sql_expect(db, q, 0); e != .None {
				return 0, .Plain, e
			}
		}
	}
	stmt, perr := sql_prepare(db, "SELECT authority, instance, version, next_row, next_generation FROM meta WHERE singleton=1")
	if perr != .None {
		return 0, .Plain, .Corrupt
	}
	defer _ = sql_finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {
		return 0, .Plain, .Corrupt
	}
	n, ok := column_blob(stmt, 0, authority[:])
	if !ok || n != 16 {
		return 0, .Plain, .Corrupt
	}
	instance_len, ok = column_text(stmt, 1, instance_buf)
	if !ok || instance_len == 0 || !column_is_int(stmt, 2) || !column_is_int(stmt, 3) || !column_is_int(stmt, 4) {
		return 0, .Plain, .Corrupt
	}
	if sqlite3_column_int64(stmt, 2) != 1 || sqlite3_column_int64(stmt, 3) < 1 || sqlite3_column_int64(stmt, 4) < 1 {
		return 0, .Plain, .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Plain, .Corrupt
	}
	for q in INVARIANTS {
		if e := read_halted(budget); e != .None {
			return 0, .Plain, e
		}
		if e := sql_expect(db, q, 0); e != .None {
			return 0, .Plain, e
		}
	}
	if hooks == .Hook {
		if e := sql_validate_hook(db, budget); e != .None {
			return 0, .Plain, e
		}
		// Each source has one extension owner.
		if bound_tables == 1 {
			if e := read_halted(budget); e != .None {
				return 0, .Plain, e
			}
			if e := sql_expect(db, "SELECT count(*) FROM source_bindings b JOIN hook_sources h ON h.source=b.source", 0); e != .None {
				return 0, .Plain, e
			}
		}
	}
	return instance_len, hooks, .None
}

// Version 2 schema. Created only by `init --bind`. It shares the application
// id with version 1 and differs by meta.version and its table set, so neither
// validator accepts the other store. It never carries the binding table.
@(private)
SCHEMA_BOUND := [?]cstring {
	"CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), instance TEXT NOT NULL CHECK(length(instance) BETWEEN 1 AND 64), version INTEGER NOT NULL CHECK(version=2), next_row INTEGER NOT NULL CHECK(next_row>=1), next_generation INTEGER NOT NULL CHECK(next_generation>=1)) STRICT",
	"CREATE TABLE bindings (source TEXT PRIMARY KEY CHECK(length(source) BETWEEN 1 AND 64), sink TEXT NOT NULL CHECK(sink IN ('local-sink-1','local-sink-2')), mode INTEGER NOT NULL CHECK(mode IN (0,1))) STRICT",
	"CREATE TABLE sinks (sink TEXT PRIMARY KEY CHECK(sink IN ('local-sink-1','local-sink-2')), dir TEXT NOT NULL UNIQUE CHECK(dir IN ('sink-1','sink-2')), dev INTEGER NOT NULL, ino INTEGER NOT NULL, UNIQUE(dev,ino)) STRICT",
	"CREATE TABLE sources (source TEXT PRIMARY KEY, cursor INTEGER NOT NULL CHECK(cursor>=0), FOREIGN KEY(source) REFERENCES bindings(source)) STRICT",
	"CREATE TABLE events (row_id INTEGER PRIMARY KEY, source TEXT NOT NULL, event_id TEXT NOT NULL CHECK(length(event_id) BETWEEN 1 AND 64), position INTEGER NOT NULL CHECK(position>0), payload BLOB NOT NULL CHECK(length(payload)<=32768), sink TEXT NOT NULL, token TEXT NOT NULL UNIQUE CHECK(length(token)=32), phase INTEGER NOT NULL CHECK(phase BETWEEN 0 AND 3), published INTEGER NOT NULL CHECK(published IN (0,1)), generation INTEGER NOT NULL CHECK(generation>=0), revision INTEGER NOT NULL CHECK(revision>=1), waiting INTEGER NOT NULL CHECK(waiting IN (0,1)), quarantined INTEGER NOT NULL CHECK(quarantined IN (0,1)), fault INTEGER NOT NULL CHECK(fault BETWEEN 0 AND 255), UNIQUE(source,event_id), UNIQUE(source,position), FOREIGN KEY(source) REFERENCES sources(source), FOREIGN KEY(sink) REFERENCES sinks(sink)) STRICT",
	"CREATE TABLE attempts (generation INTEGER PRIMARY KEY CHECK(generation>=1), row_id INTEGER NOT NULL, owner BLOB NOT NULL UNIQUE CHECK(length(owner)=16), armed INTEGER NOT NULL CHECK(armed IN (0,1)), outcome INTEGER NOT NULL CHECK(outcome BETWEEN 0 AND 2), closed INTEGER NOT NULL CHECK(closed IN (0,1)), fault INTEGER NOT NULL CHECK(fault BETWEEN 0 AND 255), FOREIGN KEY(row_id) REFERENCES events(row_id)) STRICT",
	"CREATE TABLE receipts (receipt_id INTEGER PRIMARY KEY, row_id INTEGER NOT NULL UNIQUE, generation INTEGER NOT NULL, sink TEXT NOT NULL, FOREIGN KEY(row_id) REFERENCES events(row_id), FOREIGN KEY(generation) REFERENCES attempts(generation)) STRICT",
	"CREATE TABLE reconciliations (row_id INTEGER NOT NULL, input_revision INTEGER NOT NULL CHECK(input_revision>=1), action INTEGER NOT NULL CHECK(action IN (0,1)), sink TEXT NOT NULL, token TEXT NOT NULL, position INTEGER NOT NULL CHECK(position>0), evidence INTEGER NOT NULL CHECK(evidence BETWEEN 0 AND 2), result_revision INTEGER NOT NULL CHECK(result_revision>input_revision), PRIMARY KEY(row_id,input_revision), FOREIGN KEY(row_id) REFERENCES events(row_id)) STRICT",
}

// Invariants of a version 2 store, each a count that must be zero.
@(private)
BOUND_INVARIANTS := [?]cstring {
	// Every cursor equals its contiguous confirmed prefix.
	"SELECT count(*) FROM sources s WHERE s.cursor != (SELECT count(*) FROM events e WHERE e.source=s.source AND e.phase=3) OR s.cursor != coalesce((SELECT max(position) FROM events e WHERE e.source=s.source AND e.phase=3),0)",
	// Confirmed exactly when a receipt exists.
	"SELECT count(*) FROM events e WHERE (e.phase=3) != (EXISTS (SELECT 1 FROM receipts r WHERE r.row_id=e.row_id))",
	// One head per source at cursor+1. One waiter at cursor+2 behind a head.
	"SELECT count(*) FROM (SELECT source FROM events WHERE phase<3 AND waiting=0 GROUP BY source HAVING count(*)>1)",
	"SELECT count(*) FROM (SELECT source FROM events WHERE waiting=1 GROUP BY source HAVING count(*)>1)",
	"SELECT count(*) FROM events e JOIN sources s ON s.source=e.source WHERE e.phase<3 AND e.waiting=0 AND e.position != s.cursor+1",
	"SELECT count(*) FROM events e JOIN sources s ON s.source=e.source WHERE e.waiting=1 AND (e.phase != 0 OR e.position != s.cursor+2 OR NOT EXISTS (SELECT 1 FROM events h WHERE h.source=e.source AND h.waiting=0 AND h.phase<3))",
	"SELECT count(*) FROM events e JOIN bindings b ON b.source=e.source WHERE e.waiting=1 AND b.mode != 1",
	// An event keeps the sink its source is bound to. Every bound sink is pinned.
	"SELECT count(*) FROM events e JOIN bindings b ON b.source=e.source WHERE e.sink != b.sink",
	"SELECT count(*) FROM bindings b WHERE NOT EXISTS (SELECT 1 FROM sinks s WHERE s.sink=b.sink)",
	"SELECT count(*) FROM sinks s WHERE NOT EXISTS (SELECT 1 FROM bindings b WHERE b.sink=s.sink)",
	// Success markers, generations and quarantine follow the phase.
	"SELECT count(*) FROM events WHERE published=1 AND phase NOT IN (1,3)",
	"SELECT count(*) FROM events WHERE phase IN (1,2,3) AND generation=0",
	"SELECT count(*) FROM events WHERE quarantined=1 AND phase != 2",
	"SELECT count(*) FROM events e WHERE e.generation != coalesce((SELECT max(a.generation) FROM attempts a WHERE a.row_id=e.row_id),0)",
	// The newest attempt agrees with the event phase.
	"SELECT count(*) FROM events e WHERE e.phase=1 AND NOT EXISTS (SELECT 1 FROM attempts a WHERE a.generation=e.generation AND a.outcome=e.published)",
	"SELECT count(*) FROM events e WHERE e.phase=2 AND NOT EXISTS (SELECT 1 FROM attempts a WHERE a.generation=e.generation AND a.outcome=2)",
	"SELECT count(*) FROM events e WHERE e.phase=3 AND NOT EXISTS (SELECT 1 FROM attempts a WHERE a.generation=e.generation AND a.outcome=1)",
	"SELECT count(*) FROM events e WHERE e.phase=0 AND EXISTS (SELECT 1 FROM attempts a WHERE a.row_id=e.row_id AND a.outcome != 2)",
	// Attempt history is well formed.
	"SELECT count(*) FROM attempts WHERE outcome=1 AND armed=0",
	"SELECT count(*) FROM attempts WHERE outcome != 0 AND closed=0",
	"SELECT count(*) FROM (SELECT row_id FROM attempts WHERE outcome=1 GROUP BY row_id HAVING count(*)>1)",
	"SELECT count(*) FROM attempts a WHERE a.outcome=0 AND a.generation != (SELECT max(b.generation) FROM attempts b WHERE b.row_id=a.row_id)",
	// A receipt joins the event, its sink and its published attempt.
	"SELECT count(*) FROM receipts r JOIN events e ON e.row_id=r.row_id WHERE r.generation != e.generation OR r.sink != e.sink",
	"SELECT count(*) FROM receipts r WHERE NOT EXISTS (SELECT 1 FROM attempts a WHERE a.generation=r.generation AND a.row_id=r.row_id AND a.outcome=1)",
	// A recorded decision never claims a later revision than the event has.
	"SELECT count(*) FROM reconciliations c JOIN events e ON e.row_id=c.row_id WHERE c.result_revision > e.revision OR c.token != e.token OR c.position != e.position OR c.sink != e.sink",
}

// Reads the store version after the shared identity check. Anything but 1 or
// 2 is unsupported.
@(private)
sql_format :: proc(db: rawptr) -> (format: Format, err: Error) {
	if e := sql_expect(db, "PRAGMA application_id", APPLICATION_ID); e != .None {
		return .Legacy_V1, e
	}
	version, found, verr := sql_int(db, "SELECT version FROM meta WHERE singleton=1", nil)
	if verr != .None {
		return .Legacy_V1, .Corrupt
	}
	if !found {
		return .Legacy_V1, .Corrupt
	}
	switch version {
	case 1:
		return .Legacy_V1, .None
	case 2:
		return .Bound_V2, .None
	}
	return .Legacy_V1, .Unsupported
}

// Identity and structure of an opened version 2 database. The catalog is the
// version 2 schema and optionally all hook tables.
@(private)
sql_validate_bound :: proc(db: rawptr, instance_buf: []u8, authority: ^[16]u8, budget := Budget{}) -> (instance_len: int, err: Error) {
	if e := sql_expect(db, "PRAGMA application_id", APPLICATION_ID); e != .None {
		return 0, e
	}
	base, serr := schema_exact(db, SCHEMA_BOUND[:])
	if serr != .None {
		return 0, serr
	}
	if base != len(SCHEMA_BOUND) {
		return 0, .Corrupt
	}
	hooks, herr := sql_hook_shape(db)
	if herr != .None {
		return 0, herr
	}
	hook_tables: i64 = len(HOOK_SCHEMA) if hooks == .Hook else 0
	if e := schema_closed(db, base + hook_tables); e != .None {
		return 0, e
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
	if sqlite3_column_int64(stmt, 2) != 2 || sqlite3_column_int64(stmt, 3) < 1 || sqlite3_column_int64(stmt, 4) < 1 {
		return 0, .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	bound, bfound, berr := sql_int(db, "SELECT count(*) FROM bindings", nil)
	if berr != .None || !bfound || bound < 1 || bound > 16 {
		return 0, .Corrupt
	}
	for q in BOUND_INVARIANTS {
		if e := read_halted(budget); e != .None {
			return 0, e
		}
		if e := sql_expect(db, q, 0); e != .None {
			return 0, e
		}
	}
	if hooks == .Hook {
		if e := sql_validate_hook(db, budget); e != .None {
			return 0, e
		}
		// A registration never stands without its immutable source mapping.
		if e := read_halted(budget); e != .None {
			return 0, e
		}
		if e := sql_expect(db, "SELECT count(*) FROM hook_sources h WHERE NOT EXISTS (SELECT 1 FROM bindings b WHERE b.source=h.source)", 0); e != .None {
			return 0, e
		}
	}
	return instance_len, .None
}

// Reads up to len(out) integer columns of the single row of a query.
@(private)
sql_ints :: proc(db: rawptr, sql: cstring, args: []Arg, out: []i64) -> (found: bool, err: Error) {
	stmt, perr := sql_prepare(db, sql)
	if perr != .None {
		return false, perr
	}
	defer _ = sql_finish(stmt)
	if berr := sql_bind_all(stmt, args); berr != .None {
		return false, berr
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return false, .None
	}
	if rc != SQLITE_ROW {
		return false, sql_error(rc)
	}
	for i in 0 ..< len(out) {
		c := i32(i)
		if !column_is_int(stmt, c) {
			return false, .Corrupt
		}
		out[i] = sqlite3_column_int64(stmt, c)
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return false, .Corrupt
	}
	return true, .None
}
