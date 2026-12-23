#+build darwin
// External consumer of odin/storagecompact and its Darwin adapter. Fixtures are
// new private databases below the .raven directory of the working directory.
// The gate runs these from a fresh directory for each build mode.
package storagecompact_native

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import ds "../../../odin/doctorstorage"
import sc"../../../odin/storagecompact"
import local "../../../odin/storagecompact/local"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(private = "file")
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_exec :: proc "c" (db: rawptr, sql: cstring, cb: rawptr, arg: rawptr, err: ^cstring) -> i32 ---
}

@(private = "file")
BLOB_BYTES :: 524288

@(private = "file")
private_dir :: proc(path: string) {
	assert(posix.mkdir(fmt.ctprintf("%s", path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
fixture :: proc(name: string) -> string {
	buf: [4096]u8
	cwd := posix.getcwd(raw_data(buf[:]), size_of(buf))
	root := fmt.tprintf("%s/.raven/%s", cwd, name)
	private_dir(root)
	private_dir(fmt.tprintf("%s/memory", root))
	return root
}

// A store with one retained row and a deleted large blob.
@(private = "file")
make_store :: proc(path: string) {
	db: rawptr
	name := fmt.ctprintf("%s", path)
	assert(sqlite3_open_v2(name, &db, 0x2 | 0x4, nil) == 0)
	sql := fmt.ctprintf(
		"CREATE TABLE kept(v TEXT); INSERT INTO kept VALUES('sentinel'); CREATE TABLE gone(v BLOB);" +
		"INSERT INTO gone VALUES(zeroblob(%d)); DELETE FROM gone;",
		BLOB_BYTES,
	)
	assert(sqlite3_exec(db, sql, nil, nil, nil) == 0)
	assert(sqlite3_close(db) == 0)
	assert(posix.chmod(name, transmute(posix.mode_t)u16(0o600)) == .OK)
}

@(private = "file")
size_of_file :: proc(path: string) -> u64 {
	s: posix.stat_t
	assert(posix.stat(fmt.ctprintf("%s", path), &s) == .OK)
	return u64(s.st_size)
}

// The lowest free descriptor. A leak raises it.
@(private = "file")
next_descriptor :: proc() -> i32 {
	fd := posix.open("/dev/null", {})
	assert(i32(fd) >= 0)
	posix.close(fd)
	return i32(fd)
}

@(private = "file")
request :: proc(root: string, apply: bool) -> local.Request {
	return local.Request{home = root, cwd = root, memory_root = "memory", apply = apply}
}

@(test)
test_estimate_bounds :: proc(t: ^testing.T) {
	e, why := sc.estimate({1024, 2, 0, 512})
	testing.expect_value(t, why, sc.Refusal.None)
	testing.expect_value(t, e.reclaimable_bytes, u64(0))
	e, why = sc.estimate({131072, 2, 2, 65536})
	testing.expect_value(t, why, sc.Refusal.None)
	testing.expect_value(t, e.reclaimable_bytes, u64(131072))
	corrupt := []sc.Raw{
		{0, 0, 0, 512}, {1024, 2, 3, 512}, {1025, 2, 0, 512}, {1026, 2, 0, 513},
		{512, 2, 0, 256}, {262144, 2, 0, 131072}, {1024, -1, 0, 512}, {1024, 2, -1, 512},
	}
	for raw in corrupt {
		_, refused := sc.estimate(raw)
		testing.expectf(t, refused == .Corrupt, "admitted %v", raw)
	}
	_, why = sc.estimate({0, i64(max(u32)) + 1, 0, 512})
	testing.expect_value(t, why, sc.Refusal.Overflow)
	_, fits := sc.checked_mul(max(u64), 2)
	testing.expect(t, !fits)
}

@(test)
test_selection_collapses_files :: proc(t: ^testing.T) {
	items := []sc.Candidate{
		{"/a/z.db", {ino = 1, size = 512}, 0},
		{"/a.db", {ino = 2, size = 512}, 1},
		{"/a/b.db", {ino = 1, size = 512}, 2},
	}
	scratch: [3]int
	kept, why := sc.select(items, scratch[:])
	testing.expect_value(t, why, sc.Refusal.None)
	testing.expect_value(t, kept, 2)
	testing.expect_value(t, items[0].path, "/a/b.db")
	testing.expect_value(t, items[1].path, "/a.db")

	drifted := []sc.Candidate{{"/a.db", {ino = 1, size = 512}, 0}, {"/b.db", {ino = 1, size = 1024}, 1}}
	_, why = sc.select(drifted, scratch[:])
	testing.expect_value(t, why, sc.Refusal.Changed)
	testing.expect(t, sc.database_name("x.db") && sc.database_name("x.sqlite"))
	testing.expect(t, !sc.database_name(".db") && !sc.database_name("x.DB") && !sc.database_name("x.sqlite-wal"))
}

@(test)
test_plan_then_apply :: proc(t: ^testing.T) {
	root := fixture("apply")
	path := fmt.tprintf("%s/memory/one.db", root)
	make_store(path)
	before := size_of_file(path)
	descriptor := next_descriptor()

	plan := local.run(request(root, false), context.allocator)
	defer local.outcome_destroy(&plan)
	testing.expect_value(t, plan.run.refusal, sc.Refusal.None)
	testing.expect_value(t, plan.run.issued, 0)
	testing.expect_value(t, len(plan.rows), 1)
	if len(plan.rows) != 1 {return}
	testing.expect_value(t, plan.rows[0].estimate.bytes, before)
	testing.expect(t, plan.rows[0].estimate.reclaimable_bytes >= BLOB_BYTES / 2)
	testing.expect_value(t, size_of_file(path), before)

	done := local.run(request(root, true), context.allocator)
	defer local.outcome_destroy(&done)
	testing.expect_value(t, done.run.refusal, sc.Refusal.None)
	testing.expect_value(t, done.run.completed, 1)
	testing.expect(t, size_of_file(path) < before)
	if len(done.rows) == 1 {testing.expect_value(t, done.rows[0].bytes_after, size_of_file(path))}
	testing.expect_value(t, next_descriptor(), descriptor)
}

@(private = "file")
Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
budget_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, location)
}

// Every allocation in turn fails. Nothing leaks, no descriptor stays open and
// the store is not written.
@(test)
test_allocation_failures :: proc(t: ^testing.T) {
	root := fixture("allocation")
	path := fmt.tprintf("%s/memory/one.db", root)
	make_store(path)
	before := size_of_file(path)
	descriptor := next_descriptor()
	succeeded := false
	for limit in 0 ..< 512 {
		budget := Budget{context.allocator, limit}
		o := local.run(request(root, false), mem.Allocator{budget_proc, &budget})
		why := o.run.refusal
		local.outcome_destroy(&o)
		testing.expect_value(t, next_descriptor(), descriptor)
		if why == .None {
			succeeded = true
			break
		}
		testing.expect_value(t, why, sc.Refusal.Allocation)
	}
	testing.expect(t, succeeded)
	testing.expect_value(t, size_of_file(path), before)
}

// The deepest admitted directory still plans. One entry below it cuts the whole
// plan, so no shallower store is compacted either.
@(test)
test_depth_limit :: proc(t: ^testing.T) {
	root := fixture("depth")
	deepest := fmt.tprintf("%s/memory", root)
	for _ in 0 ..< ds.MAX_DEPTH {
		deepest = fmt.tprintf("%s/d", deepest)
		private_dir(deepest)
	}
	path := fmt.tprintf("%s/one.db", deepest)
	make_store(path)
	beyond := fmt.tprintf("%s/d", deepest)
	private_dir(beyond)

	admitted := local.run(request(root, false), context.allocator)
	defer local.outcome_destroy(&admitted)
	testing.expect_value(t, admitted.run.refusal, sc.Refusal.None)
	testing.expect_value(t, len(admitted.rows), 1)

	make_store(fmt.tprintf("%s/two.db", beyond))
	before := size_of_file(path)
	descriptor := next_descriptor()
	cut := local.run(request(root, true), context.allocator)
	defer local.outcome_destroy(&cut)
	testing.expect_value(t, cut.run.refusal, sc.Refusal.Limit)
	testing.expect_value(t, cut.run.issued, 0)
	testing.expect_value(t, size_of_file(path), before)
	testing.expect_value(t, next_descriptor(), descriptor)
}
