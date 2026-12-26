#+build darwin
// Package sqlitefile answers one question about an open database of Hako's
// pinned SQLite archive: is the file SQLite really holds the file its caller
// pinned. SQLite opens by path, so a swap during the open can give it another
// file while every later path check sees the right one again.
//
// Gekko gap: this reads the pinned unix VFS layout. A Gekko interface should own
// the comparison and refuse an unsupported VFS or layout itself.
package sqlitefile

import "core:sys/posix"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign sqlite {
	sqlite3_file_control :: proc "c" (db: rawptr, schema: cstring, op: i32, arg: rawptr) -> i32 ---
	sqlite3_vfs_find :: proc "c" (name: cstring) -> rawptr ---
}

// The VFS a caller passes to sqlite3_open_v2. Any other one is refused.
VFS :: "unix"

@(private)
FCNTL_FILE_POINTER :: 7

// The prefix of unixFile in the pinned amalgamation (src/os_unix.c). Every unix
// VFS file of that build starts with it. opened_file_is checks the VFS before it
// reads fd, so another layout is refused. A new SQLite pin must recheck it.
@(private)
Unix_File :: struct {
	methods, vfs, inode: rawptr,
	fd:                  i32,
}

// Compare the descriptor SQLite holds for the main database with the pinned
// device and inode. Call it before the first statement. Any doubt is false.
opened_file_is :: proc(db: rawptr, device, inode: u64) -> bool {
	file: ^Unix_File
	if sqlite3_file_control(db, "main", FCNTL_FILE_POINTER, &file) != 0 {return false}
	if file == nil || file.methods == nil || file.vfs == nil || file.vfs != sqlite3_vfs_find(VFS) {return false}
	st: posix.stat_t
	if posix.fstat(posix.FD(file.fd), &st) != .OK {return false}
	return u64(st.st_dev) == device && u64(st.st_ino) == inode
}
