#+build darwin
package instances

// Private SQLite primitives over Hako's pinned archive. Every database here is
// in memory, built from a validated image, so no file has writable sidecars.

import "core:mem"
import d "decision"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(default_calling_convention = "c")
foreign sqlite {
	@(private)
	sqlite3_open :: proc(name: cstring, db: ^rawptr) -> i32 ---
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
	sqlite3_bind_blob :: proc(stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_text :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_blob :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc(stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_malloc64 :: proc(n: u64) -> rawptr ---
	@(private)
	sqlite3_free :: proc(p: rawptr) ---
	@(private)
	sqlite3_serialize :: proc(db: rawptr, schema: cstring, size: ^i64, flags: u32) -> rawptr ---
	@(private)
	sqlite3_deserialize :: proc(db: rawptr, schema: cstring, data: rawptr, size: i64, capacity: i64, flags: u32) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_NOMEM :: 7
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_NULL :: 5

@(private)
APPLICATION_ID :: 1313424969

// Version 2 adds the workflow selector and the private environment. A version 1
// image is read under its equal-scope rule and converted by the next write.
@(private)
SCHEMA :: "CREATE TABLE instances (profile TEXT NOT NULL CHECK(length(profile) BETWEEN 1 AND 128), scope INTEGER NOT NULL CHECK(scope IN (0,1)), identity TEXT NOT NULL CHECK(length(identity) BETWEEN 1 AND 128), deleted INTEGER NOT NULL CHECK(deleted IN (0,1)), revision INTEGER NOT NULL CHECK(revision>0), workflow TEXT, display_name TEXT, workflow_revision BLOB, plan_instance BLOB, workflow_scope INTEGER, environment BLOB, PRIMARY KEY(profile,scope,identity), CHECK((deleted=1 AND workflow IS NULL AND display_name IS NULL AND workflow_revision IS NULL AND plan_instance IS NULL AND workflow_scope IS NULL AND environment IS NULL) OR (deleted=0 AND workflow IS NOT NULL AND display_name IS NOT NULL AND length(workflow_revision)=32 AND length(plan_instance)=32 AND workflow_scope IS NOT NULL AND workflow_scope IN (0,1,2) AND environment IS NOT NULL AND length(environment)<=2048))) STRICT, WITHOUT ROWID"

@(private)
SCHEMA_V1 ::"CREATE TABLE instances (profile TEXT NOT NULL CHECK(length(profile) BETWEEN 1 AND 128), scope INTEGER NOT NULL CHECK(scope IN (0,1)), identity TEXT NOT NULL CHECK(length(identity) BETWEEN 1 AND 128), deleted INTEGER NOT NULL CHECK(deleted IN (0,1)), revision INTEGER NOT NULL CHECK(revision>0), workflow TEXT, display_name TEXT, workflow_revision BLOB, plan_instance BLOB, PRIMARY KEY(profile,scope,identity), CHECK((deleted=1 AND workflow IS NULL AND display_name IS NULL AND workflow_revision IS NULL AND plan_instance IS NULL) OR (deleted=0 AND workflow IS NOT NULL AND display_name IS NOT NULL AND length(workflow_revision)=32 AND length(plan_instance)=32))) STRICT, WITHOUT ROWID"

// Versions 4 and 5 add the configuration documents to versions 2 and 3.
@(private)
CONFIGURATIONS_SCHEMA :: "CREATE TABLE configurations (profile TEXT NOT NULL, scope INTEGER NOT NULL CHECK(scope IN (0,1)), identity TEXT NOT NULL, document BLOB NOT NULL CHECK(length(document) BETWEEN 1 AND 16384), PRIMARY KEY(profile,scope,identity)) STRICT, WITHOUT ROWID"

@(private)
has_executions :: proc "contextless" (version: int) -> bool { return version == 3 || version == 5 }

@(private)
has_configurations :: proc "contextless" (version: int) -> bool { return version >= 4 }

// One stored key.
@(private)
Row :: struct {
	profile:  Text,
	scope:    Scope,
	identity: Text,
	deleted:  bool,
	revision: u64,
	binding:  Binding,
	meta:     Stored_Meta,
}

@(private)
db_exec :: proc(db: rawptr, sql: cstring) -> bool {
	stmt: rawptr
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return false }
	defer sqlite3_finalize(stmt)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return true
		case SQLITE_ROW:
		case: return false
		}
	}
}

// True when the fixed query returns exactly one row holding this integer.
@(private)
db_scalar :: proc(db: rawptr, sql: cstring, expected: i64) -> bool {
	stmt: rawptr
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return false }
	defer sqlite3_finalize(stmt)
	return sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) == SQLITE_INTEGER &&
		sqlite3_column_int64(stmt, 0) == expected && sqlite3_step(stmt) == SQLITE_DONE
}

@(private)
col_string :: proc(stmt: rawptr, col: i32) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT { return "", false }
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 { return "", false }
	return string(([^]u8)(data)[:n]), true
}

@(private)
col_digest :: proc(stmt: rawptr, col: i32, out: ^[32]u8) -> bool {
	if sqlite3_column_type(stmt, col) != SQLITE_BLOB { return false }
	data := sqlite3_column_blob(stmt, col)
	if data == nil || sqlite3_column_bytes(stmt, col) != 32 { return false }
	copy(out[:], ([^]u8)(data)[:32])
	return true
}

@(private)
db_new :: proc() -> (db: rawptr, ok: bool) {
	if sqlite3_open(":memory:", &db) != SQLITE_OK {
		if db != nil { _ = sqlite3_close(db) }
		return nil, false
	}
	if !db_exec(db, "PRAGMA trusted_schema=OFF") || !db_exec(db, "PRAGMA secure_delete=ON") {
		_ = sqlite3_close(db)
		return nil, false
	}
	return db, true
}

// An empty database holding the fixed format.
@(private)
db_create :: proc() -> (db: rawptr, why: Error) {
	ok: bool
	db, ok = db_new()
	if !ok { return nil, .Resource }
	if !db_exec(db, SCHEMA) || !db_exec(db, "PRAGMA application_id=1313424969") || !db_exec(db, "PRAGMA user_version=2") {
		_ = sqlite3_close(db)
		return nil, .IO
	}
	return db, .None
}

// Load a private writable copy of the image into memory.
@(private)
db_from_image :: proc(image: []u8) -> (db: rawptr, version: int, why: Error) {
	// Header bytes 18 and 19 select rollback journaling. WAL images are refused.
	if len(image) < 512 || string(image[:16]) != "SQLite format 3\x00" { return nil, 0, .Corrupt }
	if image[18] != 1 || image[19] != 1 { return nil, 0, .Unsupported }
	ok: bool
	db, ok = db_new()
	if !ok { return nil, 0, .Resource }
	buffer := sqlite3_malloc64(u64(len(image)))
	if buffer == nil {
		_ = sqlite3_close(db)
		return nil, 0, .Resource
	}
	mem.copy(buffer, raw_data(image), len(image))
	// FREEONCLOSE and RESIZEABLE. SQLite frees the buffer even on failure.
	if sqlite3_deserialize(db, "main", buffer, i64(len(image)), i64(len(image)), 1 | 2) != SQLITE_OK {
		_ = sqlite3_close(db)
		return nil, 0, .Corrupt
	}
	// The replaced main database has fresh flags, so clear deleted bytes again.
	valid: bool
	version, valid = db_valid(db)
	if !valid || !db_exec(db, "PRAGMA secure_delete=ON") {
		_ = sqlite3_close(db)
		return nil, 0, .Corrupt
	}
	return db, version, .None
}

@(private)
db_table_is :: proc(db: rawptr, query: cstring, expected: string) -> bool {
	stmt: rawptr
	if sqlite3_prepare_v2(db, query, -1, &stmt, nil) != SQLITE_OK { return false }
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW { return false }
	sql, ok := col_string(stmt, 0)
	return ok && sql == expected
}

// Exactly one known format. The version and the table text must agree.
@(private)
db_valid :: proc(db: rawptr) -> (version: int, valid: bool) {
	if !db_scalar(db, "PRAGMA application_id", APPLICATION_ID) { return }
	for candidate in 1 ..= 5 {
		if db_scalar(db, "PRAGMA user_version", i64(candidate)) { version = candidate }
	}
	if version == 0 { return }
	tables: i64 = 4 if has_executions(version) else 1
	if has_configurations(version) {
		tables += 1
		if !db_table_is(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='configurations'", CONFIGURATIONS_SCHEMA) { return }
	}
	if !db_scalar(db, "SELECT count(*) FROM sqlite_master", tables) { return }
	if !db_table_is(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='instances'", SCHEMA if version >= 2 else SCHEMA_V1) { return }
	if has_executions(version) && !(db_table_is(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='selections'", SELECTIONS_SCHEMA) &&
		db_table_is(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='executions'", EXECUTIONS_SCHEMA) &&
		db_table_is(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='sessions'", SESSIONS_SCHEMA)) { return }
	check: rawptr
	if sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &check, nil) != SQLITE_OK { return }
	defer sqlite3_finalize(check)
	if sqlite3_step(check) != SQLITE_ROW { return }
	verdict, got := col_string(check, 0)
	valid = got && verdict == "ok" && sqlite3_step(check) == SQLITE_DONE
	return
}

// Every row in bytewise key order. One malformed row rejects the whole image.
@(private)
db_rows :: proc(db: rawptr, version: int, rows: ^[dynamic]Row) -> Error {
	stmt: rawptr
	query: cstring = "SELECT profile,scope,identity,deleted,revision,workflow,display_name,workflow_revision,plan_instance,workflow_scope,environment FROM instances ORDER BY profile,scope,identity"
	if version == 1 {
		query = "SELECT profile,scope,identity,deleted,revision,workflow,display_name,workflow_revision,plan_instance FROM instances ORDER BY profile,scope,identity"
	}
	if sqlite3_prepare_v2(db, query, -1, &stmt, nil) != SQLITE_OK {
		return .Corrupt
	}
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE { return .None }
		if rc != SQLITE_ROW { return .Resource if rc == SQLITE_NOMEM else .Corrupt }
		if len(rows^) >= MAX_ROWS { return .Corrupt }
		row: Row
		profile, pok := col_string(stmt, 0)
		if !pok || !public_id(profile) { return .Corrupt }
		row.profile, _ = text_make(profile)
		identity, iok := col_string(stmt, 2)
		if !iok || !public_id(identity) { return .Corrupt }
		row.identity, _ = text_make(identity)
		for col in ([]i32{1, 3, 4}) {
			if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return .Corrupt }
		}
		scope, deleted, revision := sqlite3_column_int64(stmt, 1), sqlite3_column_int64(stmt, 3), sqlite3_column_int64(stmt, 4)
		if scope < 0 || scope > 1 || deleted < 0 || deleted > 1 || revision < 1 { return .Corrupt }
		row.scope, row.deleted, row.revision = Scope(scope), deleted == 1, u64(revision)
		if row.deleted {
			last: i32 = 11 if version >= 2 else 9
			for col in i32(5) ..< last {
				if sqlite3_column_type(stmt, col) != SQLITE_NULL { return .Corrupt }
			}
		} else {
			workflow, wok := col_string(stmt, 5)
			if !wok || !public_id(workflow) { return .Corrupt }
			row.binding.workflow, _ = text_make(workflow)
			name, nok := col_string(stmt, 6)
			if !nok || !(public_label(name) || (version >= 2 && name == "")) { return .Corrupt }
			row.meta.label, _ = text_make(name)
			if !col_digest(stmt, 7, &row.binding.revision) || !col_digest(stmt, 8, &row.binding.instance) { return .Corrupt }
			if version == 1 {
				row.meta.workflow_scope = .User if row.scope == .User else .Project
			} else {
				if sqlite3_column_type(stmt, 9) != SQLITE_INTEGER || sqlite3_column_type(stmt, 10) != SQLITE_BLOB { return .Corrupt }
				selector := sqlite3_column_int64(stmt, 9)
				if selector < 0 || selector > 2 { return .Corrupt }
				row.meta.workflow_scope = Workflow_Scope(selector)
				data := sqlite3_column_blob(stmt, 10)
				n := int(sqlite3_column_bytes(stmt, 10))
				if n < 0 || (n > 0 && data == nil) || !d.env_load(([^]u8)(data)[:n], &row.meta.env) { return .Corrupt }
			}
		}
		if _, err := append(rows, row); err != nil { return .Resource }
	}
}

@(private)
bind_string :: proc(stmt: rawptr, index: i32, value: ^Text) -> bool {
	// SQLITE_TRANSIENT copies the bytes before the call returns.
	return sqlite3_bind_text(stmt, index, &value.b[0], i32(value.n), rawptr(~uintptr(0))) == SQLITE_OK
}

// The stored document of one key, copied out. An absent document is empty.
@(private)
db_document :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, arena: mem.Allocator) -> (document: string, why: Error) {
	stmt, ok := db_keyed(db, "SELECT document FROM configurations WHERE profile=?1 AND scope=?2 AND identity=?3", profile, scope, identity)
	if !ok { return "", .Corrupt }
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE { return "", .None }
	if rc != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_BLOB { return "", .Corrupt }
	data := sqlite3_column_blob(stmt, 0)
	n := int(sqlite3_column_bytes(stmt, 0))
	if data == nil || n < 1 || n > CONFIGURATION_BYTES { return "", .Corrupt }
	buffer, err := make([]u8, n, arena)
	if err != nil { return "", .Resource }
	copy(buffer, ([^]u8)(data)[:n])
	return string(buffer), .None
}

// Replace the document of one key. An empty document removes the row.
@(private)
db_set_document :: proc(db: rawptr, profile: ^Text, scope: Scope, identity: ^Text, document: string) -> bool {
	sql: cstring = "DELETE FROM configurations WHERE profile=?1 AND scope=?2 AND identity=?3"
	if document != "" { sql = "INSERT OR REPLACE INTO configurations(profile,scope,identity,document) VALUES(?1,?2,?3,?4)" }
	stmt, ok := db_keyed(db, sql, profile, scope, identity)
	if !ok { return false }
	defer sqlite3_finalize(stmt)
	if document != "" && sqlite3_bind_blob(stmt, 4, raw_data(document), i32(len(document)), rawptr(~uintptr(0))) != SQLITE_OK { return false }
	return sqlite3_step(stmt) == SQLITE_DONE
}

// Add the document table to an image of version 2 or 3.
@(private)
db_add_configurations :: proc(db: rawptr, version: int) -> bool {
	return db_exec(db, CONFIGURATIONS_SCHEMA) &&
		db_exec(db, "PRAGMA user_version=5" if has_executions(version) else "PRAGMA user_version=4")
}

// Apply one accepted change, guarded by key, prior status and prior revision.
@(private)
db_write :: proc(db: rawptr, row: ^Row, prior_exists, prior_deleted: bool, prior_revision: u64) -> bool {
	sql: cstring = "INSERT INTO instances(deleted,revision,workflow,display_name,workflow_revision,plan_instance,profile,scope,identity,workflow_scope,environment) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?12,?13)"
	if prior_exists {
		sql = "UPDATE instances SET deleted=?1,revision=?2,workflow=?3,display_name=?4,workflow_revision=?5,plan_instance=?6,workflow_scope=?12,environment=?13 WHERE profile=?7 AND scope=?8 AND identity=?9 AND deleted=?10 AND revision=?11"
	}
	stmt: rawptr
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return false }
	defer sqlite3_finalize(stmt)
	ok := sqlite3_bind_int64(stmt, 1, 1 if row.deleted else 0) == SQLITE_OK
	ok = ok && sqlite3_bind_int64(stmt, 2, i64(row.revision)) == SQLITE_OK
	if !row.deleted {
		ok = ok && bind_string(stmt, 3, &row.binding.workflow) && bind_string(stmt, 4, &row.meta.label)
		ok = ok && sqlite3_bind_blob(stmt, 5, &row.binding.revision[0], 32, rawptr(~uintptr(0))) == SQLITE_OK
		ok = ok && sqlite3_bind_blob(stmt, 6, &row.binding.instance[0], 32, rawptr(~uintptr(0))) == SQLITE_OK
		ok = ok && sqlite3_bind_int64(stmt, 12, i64(row.meta.workflow_scope)) == SQLITE_OK
		ok = ok && sqlite3_bind_blob(stmt, 13, &row.meta.env.b[0], i32(row.meta.env.used), rawptr(~uintptr(0))) == SQLITE_OK
	}
	ok = ok && bind_string(stmt, 7, &row.profile)
	ok = ok && sqlite3_bind_int64(stmt, 8, i64(row.scope)) == SQLITE_OK
	ok = ok && bind_string(stmt, 9, &row.identity)
	if prior_exists {
		ok = ok && sqlite3_bind_int64(stmt, 10, 1 if prior_deleted else 0) == SQLITE_OK
		ok = ok && sqlite3_bind_int64(stmt, 11, i64(prior_revision)) == SQLITE_OK
	}
	return ok && sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db) == 1
}
