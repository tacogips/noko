#+test
#+build darwin
package settings_screen

import "core:fmt"
import "core:testing"
import "core:strings"
import wd "../../webdevice"

// Observe counts only in the temporary stores owned by the mounted test. Use
// the same pinned SQLite as the server and never read challenge/session bytes.
foreign import fixture_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign fixture_sqlite {
	@(link_name="sqlite3_open_v2")
	count_open :: proc "c" (cstring, ^rawptr, i32, cstring) -> i32 ---
	@(link_name="sqlite3_close")
	count_close :: proc "c" (rawptr) -> i32 ---
	@(link_name="sqlite3_prepare_v2")
	count_prepare :: proc "c" (rawptr, cstring, i32, ^rawptr, ^cstring) -> i32 ---
	@(link_name="sqlite3_step")
	count_step :: proc "c" (rawptr) -> i32 ---
	@(link_name="sqlite3_finalize")
	count_finalize :: proc "c" (rawptr) -> i32 ---
	@(link_name="sqlite3_changes")
	count_changes :: proc "c" (rawptr) -> i32 ---
	@(link_name="sqlite3_column_int64")
	count_value :: proc "c" (rawptr, i32) -> i64 ---
}

@(private)
connection_count_rows :: proc(t: ^testing.T, root: string, database: cstring, query: cstring, expected: i64) -> bool {
	n, ok := connection_rows(t, root, database, query)
	return ok && testing.expect_value(t, n, expected)
}

@(private)
connection_rows :: proc(t: ^testing.T, root: string, database: cstring, query: cstring) -> (i64, bool) {
	name := fmt.ctprintf("%s/%s", root, database)
	db, statement: rawptr
	status := count_open(name, &db, 0x01000001, nil) // NOFOLLOW | READONLY
	defer if db != nil {testing.expect_value(t, count_close(db), i32(0))}
	if !testing.expect_value(t, status, i32(0)) {return 0, false}
	if !testing.expect_value(t, count_prepare(db, query, -1, &statement, nil), i32(0)) {return 0, false}
	defer testing.expect_value(t, count_finalize(statement), i32(0))
	if !testing.expect_value(t, count_step(statement), i32(100)) {return 0, false}
	n := count_value(statement, 0)
	return n, testing.expect_value(t, count_step(statement), i32(101))
}

@(private)
connection_expire_device :: proc(t: ^testing.T, root: string, code: [wd.CODE_LEN]u8) -> bool {
	local := code
	for value in local {
		if !strings.contains_rune("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_", rune(value)) {return false}
	}
	name := fmt.ctprintf("%s/%s", root, "device_auth.sqlite") // synthetic store only
	query := fmt.ctprintf("UPDATE devices SET expires_at_sec=created_at_sec WHERE status=0 AND code='%s'", string(local[:]))
	db, statement: rawptr
	status := count_open(name, &db, 0x01000002, nil) // NOFOLLOW | READWRITE
	defer if db != nil {testing.expect_value(t, count_close(db), i32(0))}
	if !testing.expect_value(t, status, i32(0)) {return false}
	if !testing.expect_value(t, count_prepare(db, query, -1, &statement, nil), i32(0)) {return false}
	defer testing.expect_value(t, count_finalize(statement), i32(0))
	return testing.expect_value(t, count_step(statement), i32(101)) && testing.expect_value(t, count_changes(db), i32(1))
}
