package x

import "core:mem"
import "core:strings"

foreign import digest_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

foreign digest_sqlite {
	@(private, link_name = "sqlite3_open_v2")
	digest_sql_open :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private, link_name = "sqlite3_close")
	digest_sql_close :: proc "c" (db: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_exec")
	digest_sql_exec :: proc "c" (db: rawptr, sql: cstring, callback, user, err: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_prepare_v2")
	digest_sql_prepare :: proc "c" (db: rawptr, sql: cstring, bytes: i32, stmt: ^rawptr, tail: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_step")
	digest_sql_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_finalize")
	digest_sql_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_bind_text")
	digest_sql_text :: proc "c" (stmt: rawptr, col: i32, data: rawptr, bytes: i32, destroy: rawptr) -> i32 ---
	@(private, link_name = "sqlite3_column_text")
	digest_sql_column :: proc "c" (stmt: rawptr, col: i32) -> [^]u8 ---
	@(private, link_name = "sqlite3_column_bytes")
	digest_sql_size :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private, link_name = "sqlite3_malloc64")
	digest_sql_malloc :: proc "c" (size: u64) -> [^]u8 ---
	@(private, link_name = "sqlite3_free")
	digest_sql_free :: proc "c" (memory: rawptr) ---
	@(private, link_name = "sqlite3_deserialize")
	digest_sql_deserialize :: proc "c" (db: rawptr, schema: cstring, data: [^]u8, size, capacity: i64, flags: u32) -> i32 ---
	@(private, link_name = "sqlite3_serialize")
	digest_sql_serialize :: proc "c" (db: rawptr, schema: cstring, size: ^i64, flags: u32) -> [^]u8 ---
}

@(private)
DIGEST_SQL_ROW :: 100
@(private)
DIGEST_SQL_DONE :: 101

// SQLite only sees an in-memory copy. Neither its VFS nor its transaction
// machinery opens the live backing or creates sidecars next to it.
@(private)
digest_kv_open :: proc(image: []u8) -> rawptr {
	if image != nil && (len(image) < 100 || string(image[:16]) != "SQLite format 3\x00" ||
	                    image[18] != 1 || image[19] != 1) {return nil}
	db: rawptr
	keep := false
	defer if !keep && db != nil {digest_sql_close(db)}
	if digest_sql_open(":memory:", &db, 2 | 4 | 0x80, nil) != 0 || db == nil {return nil} // READWRITE | CREATE | MEMORY
	if image != nil {
		buffer := digest_sql_malloc(u64(DIGEST_DATABASE_BYTES))
		if buffer == nil {return nil}
		copy(buffer[:len(image)], image)
		// FREEONCLOSE also releases buffer on deserialize failure. The
		// capacity prevents SQLite from growing the copy beyond the bound.
		if digest_sql_deserialize(db, "main", buffer, i64(len(image)), DIGEST_DATABASE_BYTES, 1) != 0 {return nil}
	}
	if digest_sql_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=OFF; PRAGMA journal_mode=MEMORY;",
	                   nil, nil, nil) != 0 {return nil}
	// Require a real table and reject triggers on it. A schema attached
	// to an image cannot redirect the upsert or change unrelated rows.
	stmt: rawptr
	query: cstring = `SELECT 1 FROM pragma_table_list WHERE schema='main' AND lower(name)='kv_entries' AND (type!='table' OR name!='kv_entries')
	                   UNION ALL SELECT 1 FROM sqlite_schema WHERE type='trigger' AND lower(tbl_name)='kv_entries'
	                   UNION ALL SELECT 1 FROM pragma_table_list WHERE schema='main' AND name='kv_entries'
	                   AND (ncol!=5 OR (SELECT count(*) FROM pragma_table_xinfo('kv_entries')
	                   WHERE name IN ('scope','key','value_json','created_at','updated_at') AND hidden=0)!=5)
	                   UNION ALL SELECT 1 FROM pragma_index_list('kv_entries') AS idx
	                   WHERE idx.[unique] AND (idx.origin!='pk' OR
	                   (SELECT count(*) FROM pragma_index_xinfo(idx.name) AS col
	                    WHERE col.[key] AND col.coll='BINARY'
	                    AND (col.seqno=0 AND col.name='scope' OR col.seqno=1 AND col.name='key'))!=2
	                   OR (SELECT count(*) FROM pragma_index_xinfo(idx.name) WHERE [key])!=2)`
	if digest_sql_prepare(db, query, -1, &stmt, nil) != 0 {return nil}
	step := digest_sql_step(stmt)
	finished := digest_sql_finalize(stmt)
	if step != DIGEST_SQL_DONE || finished != 0 {return nil}
	keep = true
	return db
}

@(private)
digest_kv_table :: proc(db: rawptr) -> (bool, bool) {
	stmt: rawptr
	if digest_sql_prepare(db, "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='kv_entries'", -1, &stmt, nil) != 0 {
		return false, false
	}
	step := digest_sql_step(stmt)
	closed := digest_sql_finalize(stmt)
	return step == DIGEST_SQL_ROW, closed == 0 && (step == DIGEST_SQL_ROW || step == DIGEST_SQL_DONE)
}

@(private)
digest_kv_bind :: proc(stmt: rawptr, index: i32, value: string) -> bool {
	// Callers keep the arena and strings alive until statement finalization.
	return digest_sql_text(stmt, index, raw_data(value), i32(len(value)), nil) == 0
}

@(private)
digest_kv_value :: proc(db: rawptr, target: KV_State, a: mem.Allocator) -> (string, bool) {
	has_table, valid := digest_kv_table(db)
	if !valid {return "", false}
	if !has_table {return "{}", true}
	stmt: rawptr
	sql: cstring = `SELECT CASE WHEN length(value_json)<=1048576 THEN json(value_json) END
	                FROM kv_entries WHERE scope=?1 AND key=?2`
	if digest_sql_prepare(db, sql, -1, &stmt, nil) != 0 {return "", false}
	value := ""
	ok := digest_kv_bind(stmt, 1, target.scope) && digest_kv_bind(stmt, 2, target.key)
	if ok {
		switch digest_sql_step(stmt) {
		case DIGEST_SQL_DONE:
			value = "{}"
		case DIGEST_SQL_ROW:
			size := digest_sql_size(stmt, 0)
			data := digest_sql_column(stmt, 0)
			ok = size > 0 && size <= DIGEST_STATE_BYTES && data != nil
			if ok {
				text, err := strings.clone(string(data[:size]), a)
				value, ok = text, err == nil && digest_sql_step(stmt) == DIGEST_SQL_DONE
			}
		case: ok = false
		}
	}
	finished := digest_sql_finalize(stmt)
	if !ok || finished != 0 {return "", false}
	return value, true
}

@(private)
digest_kv_read :: proc(image: []u8, target: KV_State, a: mem.Allocator) -> (string, bool) {
	if image == nil {return "{}", true}
	db := digest_kv_open(image)
	if db == nil {return "", false}
	text, ok := digest_kv_value(db, target, a)
	closed := digest_sql_close(db)
	return text, ok && closed == 0
}

@(private)
digest_kv_write :: proc(image: []u8, target: KV_State, state, stamp: string,
                         a: mem.Allocator) -> (string, bool) {
	db := digest_kv_open(image)
	if db == nil {return "", false}
	out, ok := digest_kv_transaction(db, target, state, stamp, a)
	closed := digest_sql_close(db)
	return out, ok && closed == 0
}

@(private)
digest_kv_transaction :: proc(db: rawptr, target: KV_State, state, stamp: string,
                               a: mem.Allocator) -> (string, bool) {
	if digest_sql_exec(db, `BEGIN IMMEDIATE;
		CREATE TABLE IF NOT EXISTS kv_entries (
			scope TEXT NOT NULL, key TEXT NOT NULL, value_json BLOB NOT NULL,
			created_at TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(scope,key));`,
		nil, nil, nil) != 0 {return "", false}
	stmt: rawptr
	sql: cstring = `INSERT INTO kv_entries(scope,key,value_json,created_at,updated_at)
		VALUES (?1,?2,jsonb(?3),?4,?4)
		ON CONFLICT(scope,key) DO UPDATE SET value_json=excluded.value_json,updated_at=excluded.updated_at`
	if digest_sql_prepare(db, sql, -1, &stmt, nil) != 0 {return "", false}
	stepped := digest_kv_bind(stmt, 1, target.scope) && digest_kv_bind(stmt, 2, target.key) &&
	           digest_kv_bind(stmt, 3, state) && digest_kv_bind(stmt, 4, stamp) &&
	           digest_sql_step(stmt) == DIGEST_SQL_DONE
	finished := digest_sql_finalize(stmt)
	if !stepped || finished != 0 || digest_sql_exec(db, "COMMIT", nil, nil, nil) != 0 {return "", false}
	size: i64
	bytes := digest_sql_serialize(db, "main", &size, 0)
	if bytes == nil {return "", false}
	defer digest_sql_free(bytes)
	if size <= 0 || size > DIGEST_DATABASE_BYTES {return "", false}
	out, err := strings.clone(string(bytes[:size]), a)
	return out, err == nil
}
