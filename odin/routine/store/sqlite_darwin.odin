#+build darwin
package routinestore

// Private SQLite primitives over Hako's pinned amalgamation archive, produced
// by the locked mise task build:hako-sqlite. The system libsqlite3 is never
// linked. Signatures match the other users of the same archive.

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
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_extended_errcode :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_file_control :: proc "c" (db: rawptr, schema: cstring, op: i32, arg: rawptr) -> i32 ---
	@(private)
	sqlite3_vfs_find :: proc "c" (name: cstring) -> rawptr ---
	@(private)
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
}

// The prefix of unixFile in the pinned amalgamation (src/os_unix.c). Every unix
// VFS file of that build starts with it. opened_file_is checks the VFS before it
// reads fd, so another layout is refused. A new SQLite pin must recheck it.
@(private)
Unix_File :: struct {
	methods, vfs, inode: rawptr,
	fd:                  i32,
}

@(private)
SQLITE_VFS :: "unix"
@(private)
SQLITE_FCNTL_FILE_POINTER :: 7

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
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_CONSTRAINT_TRIGGER :: 1811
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
SQLITE_DBCONFIG_DEFENSIVE :: 1010
