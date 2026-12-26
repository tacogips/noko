#+test
#+build darwin
package sqlitefile

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import test_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(private = "file")
foreign test_sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
}

// SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
@(private = "file")
CREATE :: 0x2 | 0x4

// Opens name under vfs and compares it with the file at against.
@(private = "file")
holds :: proc(t: ^testing.T, name, against: cstring, vfs: cstring) -> bool {
	db: rawptr
	rc := sqlite3_open_v2(name, &db, CREATE, vfs)
	defer if db != nil {_ = sqlite3_close(db)}
	if !testing.expect_value(t, rc, i32(0)) {return false}
	st: posix.stat_t
	if !testing.expect(t, posix.stat(against, &st) == .OK) {return false}
	return opened_file_is(db, u64(st.st_dev), u64(st.st_ino))
}

@(test)
only_the_opened_file_of_the_pinned_vfs_matches :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "sqlitefile-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	first := strings.clone_to_cstring(strings.concatenate({root, "/first.db"}, context.temp_allocator), context.temp_allocator)
	second := strings.clone_to_cstring(strings.concatenate({root, "/second.db"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, holds(t, first, first, VFS))
	testing.expect(t, holds(t, second, second, VFS))
	testing.expect(t, !holds(t, first, second, VFS), "another file matched")
	// The same file through another VFS has a layout this package does not read.
	testing.expect(t, !holds(t, first, first, "unix-none"), "another VFS matched")
	testing.expect(t, !holds(t, ":memory:", first, VFS), "a database without a file matched")
	free_all(context.temp_allocator)
}
