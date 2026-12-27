// A second connection of this consumer on the pinned SQLite. It seeds rows the
// public API cannot write (shared sequences, zero and invalid sizes, times past
// the last writable year), reads the durable state without touching it, and
// holds the shared lock that makes a COMMIT busy.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import cache "../../../odin/cache"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

foreign sqlite {
	sqlite3_sourceid :: proc "c" () -> cstring ---
	sqlite3_bind_parameter_count :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, size: i32, destroy: rawptr) -> i32 ---
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
}

// The connection of the existing database of id, or nil.
raw_open :: proc(store: cache.Store, id: string) -> (db: rawptr) {
	path := fmt.ctprintf("%s/%s.cache.sqlite", store.root, id)
	if sqlite3_open_v2(path, &db, 0x2, nil) != 0 {
		check(false, "raw open")
		_ = sqlite3_close(db)
		return nil
	}
	return db
}

raw_close :: proc(db: rawptr) {
	check(sqlite3_close(db) == 0, "raw close")
}

// The text of the first column of the first row of one statement, "" for none.
raw :: proc(db: rawptr, sql: string, loc := #caller_location) -> string {
	stmt: rawptr
	if sqlite3_prepare_v2(db, strings.clone_to_cstring(sql, context.temp_allocator), -1, &stmt, nil) != 0 {
		check(false, sql, loc)
		return ""
	}
	out := ""
	rc := sqlite3_step(stmt)
	if rc == 100 {
		data := sqlite3_column_text(stmt, 0)
		n := int(sqlite3_column_bytes(stmt, 0))
		if data != nil && n > 0 {
			out = strings.clone(string(([^]u8)(data)[:n]), context.temp_allocator)
		}
	}
	check(rc == 100 || rc == 101, sql, loc)
	check(sqlite3_finalize(stmt) == 0, sql, loc)
	return out
}

// Run statements on the database of id over a connection of their own.
alter :: proc(store: cache.Store, id: string, statements: ..string, loc := #caller_location) {
	db := raw_open(store, id)
	if db == nil {
		return
	}
	defer raw_close(db)
	for sql in statements {
		_ = raw(db, sql, loc)
	}
}

// Every row with its protection, sequence, size, revision and payload bytes,
// then the policy.
durable :: proc(store: cache.Store, id: string) -> string {
	db := raw_open(store, id)
	if db == nil {
		return "unreadable"
	}
	defer raw_close(db)
	rows := raw(db, "SELECT coalesce(group_concat(line,';'),'') FROM (SELECT scope||'/'||key||':'||protected||':'||access_seq||':'||byte_count||':'||fetched_ms||':'||revision||':'||hex(payload_json) AS line FROM cache_entries ORDER BY scope,key)")
	limits := raw(db, "SELECT ttl_seconds||'/'||max_bytes||'/'||sequence FROM cache_policy WHERE id=1")
	return fmt.tprintf("%s|%s", rows, limits)
}

// The keys of every scope in binary order, without their values.
surviving :: proc(store: cache.Store, id: string) -> string {
	db := raw_open(store, id)
	if db == nil {
		return "unreadable"
	}
	defer raw_close(db)
	return raw(db, "SELECT coalesce(group_concat(line,' '),'') FROM (SELECT scope||'/'||key AS line FROM cache_entries ORDER BY scope,key)")
}

// Read every detail row on the harness's statically linked SQLite.
plan_rows :: proc(stmt: rawptr, label: string, continued: bool) -> bool {
	binds: i32 = 4 if continued else 1
	if sqlite3_bind_parameter_count(stmt) != binds {return false}
	if continued {
		if sqlite3_bind_int64(stmt, 1, 0) != 0 ||
			sqlite3_bind_text(stmt, 2, raw_data(string("s")), 1, nil) != 0 ||
			sqlite3_bind_text(stmt, 3, raw_data(string("a")), 1, nil) != 0 {return false}
	}
	if sqlite3_bind_int64(stmt, binds, 64) != 0 {return false}
	fmt.println(label)
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {return true}
		if rc != 100 {return false}
		data := sqlite3_column_text(stmt, 3)
		n := int(sqlite3_column_bytes(stmt, 3))
		if data == nil || n <= 0 {return false}
		fmt.println(string(([^]u8)(data)[:n]))
	}
}

explain_page :: proc(db: rawptr, sql, label: string, continued: bool) -> bool {
	if strings.contains_rune(sql, 0) {return false}
	query, join_err := strings.concatenate({"EXPLAIN QUERY PLAN ", sql}, context.temp_allocator)
	if join_err != nil {return false}
	cquery, c_err := strings.clone_to_cstring(query, context.temp_allocator)
	if c_err != nil || cquery == nil {return false}
	stmt: rawptr
	tail: cstring
	rc := sqlite3_prepare_v2(db, cquery, -1, &stmt, &tail)
	valid := rc == 0 && stmt != nil && tail != nil && string(tail) == ""
	observed := valid && plan_rows(stmt, label, continued)
	finalized := stmt == nil || sqlite3_finalize(stmt) == 0
	return observed && finalized
}

plans :: proc(root, first, continued: string) {
	db := raw_open({root = root}, "plain")
	if db == nil {os.exit(1)}
	fmt.println("SQLite", string(sqlite3_sourceid()))
	first_ok := explain_page(db, first, "first", false)
	next_ok := explain_page(db, continued, "continued", true)
	closed := sqlite3_close(db) == 0
	if !first_ok || !next_ok || !closed {
		fmt.eprintln("linked plan observation failed", first_ok, next_ok, closed)
		os.exit(1)
	}
	fmt.println("plans complete")
}
