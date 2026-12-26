// A second connection of this consumer on the pinned SQLite. It seeds rows the
// public API cannot write (shared sequences, zero and invalid sizes, times past
// the last writable year), reads the durable state without touching it, and
// holds the shared lock that makes a COMMIT busy.
package main

import "core:fmt"
import "core:strings"
import cache "../../../odin/cache"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

foreign sqlite {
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
