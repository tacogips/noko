#+test
#+build darwin
package researchstore

import rs ".."
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
page_fixture :: proc(t: ^testing.T) -> (string, Page_Directory) {
	root, err := os.make_directory_temp("", "research-page-*", context.allocator)
	if !testing.expect(t, err == nil) {return "", {}}
	path := strings.clone_to_cstring(root, context.temp_allocator)
	testing.expect(t, posix.chmod(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	st: posix.stat_t
	testing.expect(t, posix.lstat(path, &st) == .OK)
	return root, {u64(st.st_dev), u64(st.st_ino)}
}

@(private = "file")
page_drop :: proc(root: string) {
	if root != "" {_ = os.remove_all(root); delete(root)}
}

@(private = "file")
page_write :: proc(t: ^testing.T, root: string, sql: cstring) {
	c, err := open_conn(root, true, true)
	if !testing.expect_value(t, err, Error.None) {return}
	defer close_conn(&c)
	testing.expect_value(t, exec(c.db, sql), Error.None)
	testing.expect_value(t, commit(&c), Error.None)
}

@(private = "file")
PAGE_SEED :: "INSERT INTO threads VALUES" +
	"(7,CAST('00000000-0000-7000-8000-000000000002' AS BLOB),CAST('ops' AS BLOB),1,1,15,16,0,5)," +
	"(7,CAST('00000000-0000-7000-8000-000000000003' AS BLOB),CAST('topic:general' AS BLOB),0,0,15,0,0,6)," +
	"(-1,CAST('00000000-0000-7000-8000-000000000001' AS BLOB),CAST('forum' AS BLOB),0,0,15,0,0,7)"

@(private = "file")
page_expect_error :: proc(t: ^testing.T, root: string, dir: Page_Directory, request: rs.Page_Request, want: Error) {
	page, err := read_page(root, dir, 7, request)
	testing.expect_value(t, err, want)
	testing.expect(t, page.rows == nil && page.used == 0 && page.next == nil)
	page_release(&page)
}

@(test)
page_reads_bounded_indexed_summaries :: proc(t: ^testing.T) {
	root, dir := page_fixture(t)
	if root == "" {return}
	defer page_drop(root)
	page_expect_error(t, root, dir, {limit = 1}, .Not_Found)
	page_write(t, root, "SELECT 1")
	empty, empty_err := read_page(root, dir, 7, {limit = 100})
	testing.expect_value(t, empty_err, Error.None)
	testing.expect(t, empty.used == 0 && empty.next == nil)
	page_release(&empty)

	page_write(t, root, PAGE_SEED)
	page_write(t, root, "WITH RECURSIVE seq(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM seq WHERE n<1999) " +
		"INSERT INTO turns SELECT owner,id,n,0,zeroblob(4096),x'',x'' FROM threads,seq WHERE revision=5")
	loads := full_loads
	page, err := read_page(root, dir, 7, {limit = 2})
	defer page_release(&page)
	if !testing.expect(t, err == .None && page.used == 2 && page.next == nil) {return}
	testing.expect(t, string(page.rows[0].topic[:page.rows[0].topic_len]) == "ops")
	testing.expect(t, page.rows[0].status == .Closed && page.rows[0].failed)
	testing.expect_value(t, page.rows[0].revision, u64(5))
	testing.expect_value(t, page.rows[1].revision, u64(6))
	testing.expect_value(t, full_loads, loads)

	maximum, max_err := read_page(root, dir, max(u64), {limit = 1})
	defer page_release(&maximum)
	testing.expect(t, max_err == .None && maximum.used == 1 && maximum.next == nil)
	if maximum.used == 1 {testing.expect_value(t, maximum.rows[0].revision, u64(7))}
	page_expect_error(t, root, dir, {limit = 101}, .Invalid)
	page_expect_error(t, root, dir, {limit = 0}, .Invalid)
	page_expect_error(t, strings.concatenate({root, "\x00ignored"}, context.temp_allocator), dir, {limit = 1}, .Invalid)
	page_expect_error(t, root, {dir.device, dir.inode + 1}, {limit = 1}, .Invalid)

	c, conn_err := open_conn(root, false, false)
	if !testing.expect_value(t, conn_err, Error.None) {return}
	defer close_conn(&c)
	page_expect_plan(t, c.db, "EXPLAIN QUERY PLAN " + PAGE_FIRST_SQL, i64(7), i64(2))
	page_expect_plan(t, c.db, "EXPLAIN QUERY PLAN " + PAGE_NEXT_SQL, i64(7),
		"00000000-0000-7000-8000-000000000002", i64(2))
}

@(private = "file")
page_expect_plan :: proc(t: ^testing.T, db: rawptr, sql: cstring, args: ..Arg) {
	stmt, err := prepare(db, sql, ..args)
	if !testing.expect_value(t, err, Error.None) {return}
	defer finish(stmt)
	found, step_err := step(stmt)
	if !testing.expect(t, found && step_err == .None) {return}
	length := int(sqlite3_column_bytes(stmt, 3))
	detail := sqlite3_column_blob(stmt, 3)
	if !testing.expect(t, length > 0 && length < 512 && detail != nil) {return}
	plan := string(([^]u8)(detail)[:length])
	testing.expect(t, strings.contains(plan, "SEARCH threads USING INDEX sqlite_autoindex_threads_1"))
	found, step_err = step(stmt)
	testing.expect(t, !found && step_err == .None)
}

@(test)
page_rejects_corrupt_lookahead_and_schema :: proc(t: ^testing.T) {
	Case :: struct { set, restore: cstring }
	cases := [?]Case{
		{"UPDATE threads SET id=CAST('FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF' AS BLOB) WHERE revision=6",
		 "UPDATE threads SET id=CAST('00000000-0000-7000-8000-000000000003' AS BLOB) WHERE revision=6"},
		{"UPDATE threads SET id=CAST(x'ff'||zeroblob(1000000) AS BLOB) WHERE revision=6",
		 "UPDATE threads SET id=CAST('00000000-0000-7000-8000-000000000003' AS BLOB) WHERE revision=6"},
		{"UPDATE threads SET topic=x'ff' WHERE revision=6", "UPDATE threads SET topic=x'6f7073' WHERE revision=6"},
		{"UPDATE threads SET topic=zeroblob(1000000) WHERE revision=6",
		 "UPDATE threads SET topic=x'6f7073' WHERE revision=6"},
		{"UPDATE threads SET failed=2 WHERE revision=6", "UPDATE threads SET failed=0 WHERE revision=6"},
		{"UPDATE threads SET status=-1 WHERE revision=6", "UPDATE threads SET status=0 WHERE revision=6"},
		{"UPDATE threads SET revision=-1 WHERE revision=6", "UPDATE threads SET revision=6 WHERE revision=-1"},
	}
	root, dir := page_fixture(t)
	if root == "" {return}
	defer page_drop(root)
	page_write(t, root, PAGE_SEED)
	for entry in cases {
		c, err := open_conn(root, true, false)
		if !testing.expect_value(t, err, Error.None) {return}
		defer close_conn(&c)
		testing.expect_value(t, exec(c.db, "PRAGMA ignore_check_constraints=ON"), Error.None)
		testing.expect_value(t, exec(c.db, entry.set), Error.None)
		testing.expect_value(t, commit(&c), Error.None)
		page_expect_error(t, root, dir, {limit = 1}, .Corrupt)
		page_write(t, root, entry.restore)
	}
	page_write(t, root, "CREATE TABLE unexpected (a INTEGER)")
	page_expect_error(t, root, dir, {limit = 1}, .Corrupt)
}

@(private = "file")
Page_Allocation :: struct {
	backing: mem.Allocator,
	fail: bool,
	calls: int,
	live: rawptr,
	size, wrong: int,
}

@(private = "file")
page_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                   old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Page_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		state.calls += 1
		if state.fail {return nil, .Out_Of_Memory}
	case .Free:
		if old != state.live || old_size != state.size {state.wrong += 1}
		state.live, state.size = nil, 0
	}
	result, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if err == nil {state.live, state.size = raw_data(result), size}
	}
	return result, err
}

@(test)
page_allocation_cut_releases_the_full_owner :: proc(t: ^testing.T) {
	root, dir := page_fixture(t)
	if root == "" {return}
	defer page_drop(root)
	page_write(t, root, PAGE_SEED)
	for fail in ([2]bool{true, false}) {
		alloc := Page_Allocation{backing = context.allocator, fail = fail}
		page, err := read_page(root, dir, 7, {limit = 100}, mem.Allocator{page_alloc, &alloc})
		testing.expect_value(t, alloc.calls, 1)
		if fail {
			testing.expect(t, err == .Resource && page.rows == nil && page.used == 0)
		} else {
			testing.expect(t, err == .None && len(page.rows) == 100 && page.used == 2)
			testing.expect_value(t, alloc.size, 100 * size_of(rs.Page_Row))
		}
		page_release(&page)
		page_release(&page)
		testing.expect(t, alloc.live == nil && alloc.wrong == 0)
	}
}

@(private = "file", thread_local)
page_writer: ^Conn

@(private = "file", thread_local)
page_rival_result: Error

@(private = "file")
page_try_commit :: proc() {
	page_rival_result = commit(page_writer)
}

@(test)
page_reader_pins_snapshot_until_commit :: proc(t: ^testing.T) {
	root, dir := page_fixture(t)
	if root == "" {return}
	defer page_drop(root)
	page_write(t, root, PAGE_SEED)

	writer, writer_err := open_conn(root, true, false)
	if !testing.expect_value(t, writer_err, Error.None) {return}
	defer close_conn(&writer)
	testing.expect_value(t, sqlite3_busy_timeout(writer.db, 0), i32(0))
	testing.expect_value(t, exec(writer.db, "UPDATE threads SET revision=revision+1 WHERE revision=6"), Error.None)
	// lifetime: the synchronous barrier borrows writer only during read_page.
	page_writer = &writer
	page_read_barrier = page_try_commit
	page_rival_result = .Invalid
	first, err := read_page(root, dir, 7, {limit = 1})
	page_read_barrier, page_writer = nil, nil
	defer page_release(&first)
	testing.expect_value(t, page_rival_result, Error.Busy)
	if !testing.expect(t, err == .None && first.used == 1 && first.next != nil) {return}
	token := first.next.? or_else {}
	cursor, parsed := rs.page_cursor_parse(string(token[:]))
	if !testing.expect(t, parsed) {return}
	testing.expect_value(t, commit(&writer), Error.None)
	page_expect_error(t, root, dir, {limit = 1, cursor = cursor}, .Stale_Page)
	fresh, fresh_err := read_page(root, dir, 7, {limit = 2})
	defer page_release(&fresh)
	if testing.expect(t, fresh_err == .None && fresh.used == 2) {
		testing.expect_value(t, fresh.rows[1].revision, u64(7))
	}

	testing.expect_value(t, exec(writer.db, "BEGIN EXCLUSIVE"), Error.None)
	writer.in_txn = true
	page_expect_error(t, root, dir, {limit = 1}, .Busy)
}

@(private = "file", thread_local)
page_leaf_here, page_leaf_other, page_leaf_aside: cstring

@(private = "file")
page_swap_leaf :: proc(opened: bool) {
	if !opened {
		_ = posix.rename(page_leaf_here, page_leaf_aside)
		_ = posix.rename(page_leaf_other, page_leaf_here)
	} else {
		_ = posix.rename(page_leaf_here, page_leaf_other)
		_ = posix.rename(page_leaf_aside, page_leaf_here)
	}
}

@(test)
page_refuses_replacement_and_wal :: proc(t: ^testing.T) {
	root, dir := page_fixture(t)
	other, _ := page_fixture(t)
	defer page_drop(root)
	defer page_drop(other)
	if root == "" || other == "" {return}
	page_write(t, root, PAGE_SEED)
	page_write(t, other, PAGE_SEED)
	first, err := read_page(root, dir, 7, {limit = 1})
	defer page_release(&first)
	if !testing.expect(t, err == .None && first.next != nil) {return}
	token := first.next.? or_else {}
	cursor, parsed := rs.page_cursor_parse(string(token[:]))
	if !testing.expect(t, parsed) {return}

	page_leaf_here = strings.clone_to_cstring(strings.concatenate({root, "/research.db"}, context.temp_allocator), context.temp_allocator)
	page_leaf_other = strings.clone_to_cstring(strings.concatenate({other, "/research.db"}, context.temp_allocator), context.temp_allocator)
	page_leaf_aside = strings.clone_to_cstring(strings.concatenate({root, "/aside"}, context.temp_allocator), context.temp_allocator)
	around_open = page_swap_leaf
	page_expect_error(t, root, dir, {limit = 1}, .Invalid)
	around_open = nil
	testing.expect(t, posix.rename(page_leaf_other, page_leaf_here) == 0)
	page_expect_error(t, root, dir, {limit = 1, cursor = cursor}, .Stale_Page)

	c, conn_err := open_conn(root, true, false)
	if !testing.expect_value(t, conn_err, Error.None) {return}
	defer close_conn(&c)
	testing.expect_value(t, commit(&c), Error.None)
	testing.expect_value(t, exec(c.db, "PRAGMA journal_mode=WAL"), Error.None)
	page_expect_error(t, root, dir, {limit = 1}, .Invalid)
	close_conn(&c)
	page_expect_error(t, root, dir, {limit = 1}, .Invalid)
}

// Only the standalone page-store test binary needs to supply this marker.
// The mesh gate supplies its own marker when researchstore is a dependency.
when #config(RESEARCH_PAGE_STORE_ASAN_SHIM, false) && .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	page_asan_version_check :: proc "c" () {}
}
