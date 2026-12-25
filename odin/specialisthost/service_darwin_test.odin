#+test
#+build darwin
package specialisthost

// Rows are synthetic. TMPDIR must have no ancestor that others can write, as
// open_store refuses such a root; the gate supplies a private one.

import sp "../specialist"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
open_directory_fixture :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

@(private = "file")
Fixture :: struct {
	root:  string, // temporary allocator
	store: Store,
}

@(private = "file")
fixture_open :: proc(t: ^testing.T) -> (f: Fixture, ok: bool) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	resolved: [posix.PATH_MAX]u8
	if posix.realpath(strings.clone_to_cstring(base, context.temp_allocator), raw_data(resolved[:])) == nil {
		testing.fail_now(t, "cannot resolve TMPDIR")
	}
	template := strings.concatenate({string(cstring(raw_data(resolved[:]))), "/specialist-store.XXXXXX", "\x00"}, context.temp_allocator)
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return {}, false}
	f.root = string(made)
	store, status := open_store(f.root, .Create, open_directory_fixture)
	if !testing.expect_value(t, status, Status.Ok) {
		fixture_remove(f.root)
		return {}, false
	}
	f.store = store
	return f, true
}

@(private = "file")
fixture_remove :: proc(root: string) {
	for leaf in ([2]string{"/" + DATABASE_NAME, "/" + DATABASE_NAME + "-journal"}) {
		_ = posix.unlink(strings.clone_to_cstring(strings.concatenate({root, leaf}, context.temp_allocator), context.temp_allocator))
	}
	_ = posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
}

@(private = "file")
fixture_close :: proc(f: ^Fixture) {
	close_store(&f.store)
	fixture_remove(f.root)
}

@(private = "file")
add :: proc(t: ^testing.T, store: ^Store, id: string) {
	binding := Binding {
		config_root = "/synthetic/config",
		store_root  = "/synthetic/store",
		authority   = "00",
		workflow    = "flow",
		sequence    = 1,
		revision    = "01",
		instance    = "02",
	}
	_, status := submit(store, id, "cli", `{"workflow":"flow"}`, binding)
	testing.expect_value(t, status, Status.Ok)
}

@(private = "file")
change :: proc(t: ^testing.T, store: ^Store, statement: cstring, args: ..Value) {
	_, ok := execute(store.db, statement, ..args)
	testing.expect(t, ok)
}

@(private = "file")
expect_task :: proc(t: ^testing.T, store: ^Store, id: string, state: sp.Task_State, version: i64, owned: bool) {
	task, status := task_read(store, id)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, task.state, sp.state_name(state))
	testing.expect_value(t, task.version, version)
	testing.expect_value(t, task.has_owner, owned)
}

@(private = "file")
dispatch_is :: proc(t: ^testing.T, store: ^Store, id: string, state: sp.Dispatch_State) {
	row, ok := query(store.db, "SELECT state FROM specialist_dispatches WHERE dispatch_id=?1", 1, id)
	testing.expect(t, ok && row.found)
	testing.expect_value(t, row.texts[0], sp.dispatch_state_name(state))
}

@(private = "file")
outbox_count :: proc(t: ^testing.T, store: ^Store) -> i64 {
	row, ok := query(store.db, "SELECT count(*) FROM specialist_outbox", 1)
	testing.expect(t, ok && row.found)
	return row.integers[0]
}

@(test)
unstarted_cancels_settle_once :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	for id in ([4]string{"a", "b", "c", "p"}) {add(t, store, id)}
	_, started := start_dispatch(store, "b")
	testing.expect_value(t, started, Status.Ok)
	for id in ([3]string{"a", "b", "p"}) {
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}
	change(t, store, "INSERT INTO specialist_dispatches VALUES('p','p','child-p','prepared',0)")

	settled, status := settle_cancelled(store)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(2))
	expect_task(t, store, "a", .Cancelled, 2, false)
	expect_task(t, store, "p", .Cancelled, 2, false)
	dispatch_is(t, store, "p", .Completed)
	expect_task(t, store, "b", .Cancel_Requested, 3, true)
	dispatch_is(t, store, "b", .Running)
	expect_task(t, store, "c", .Queued, 0, false)

	// Insert, cancel and settlement.
	rows, counted := query(store.db, "SELECT count(*) FROM specialist_outbox WHERE task_id='a'", 1)
	last, read := query(store.db, "SELECT operation FROM specialist_outbox WHERE task_id='a' ORDER BY seq DESC LIMIT 1", 1)
	testing.expect(t, counted && read)
	testing.expect_value(t, rows.integers[0], i64(3))
	testing.expect_value(t, last.texts[0], sp.state_name(.Cancelled))

	before := outbox_count(t, store)
	again, repeated := settle_cancelled(store)
	testing.expect_value(t, repeated, Status.Ok)
	testing.expect_value(t, again, i64(0))
	testing.expect_value(t, outbox_count(t, store), before)

	_, relaunch := start_dispatch(store, "a")
	testing.expect_value(t, relaunch, Status.Invalid_Transition)

	testing.expect_value(t, fence_cancelled_dispatch(store, "b", "b"), Status.Ok)
	fenced, after := settle_cancelled(store)
	testing.expect_value(t, after, Status.Ok)
	testing.expect_value(t, fenced, i64(0))
}

@(test)
settlement_never_wraps_the_version :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	add(t, store, "a")
	change(t, store, "UPDATE specialist_tasks SET state=?1,version=?2 WHERE task_id='a'",
		sp.state_name(.Cancel_Requested), max(i64))
	settled, status := settle_cancelled(store)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(0))
	expect_task(t, store, "a", .Cancel_Requested, max(i64), false)
	// No transaction was left open.
	add(t, store, "b")
	// The task without a successor version takes no place in the limit.
	_, cancelled := cancel(store, "b")
	testing.expect_value(t, cancelled, Status.Ok)
	behind, next := settle_cancelled(store, 1)
	testing.expect_value(t, next, Status.Ok)
	testing.expect_value(t, behind, i64(1))
	expect_task(t, store, "b", .Cancelled, 2, false)
	expect_task(t, store, "a", .Cancel_Requested, max(i64), false)
}

@(test)
settlement_is_bounded_by_the_limit :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	for id in ([3]string{"a", "b", "c"}) {
		add(t, store, id)
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}

	first, one := settle_cancelled(store, 2)
	testing.expect_value(t, one, Status.Ok)
	testing.expect_value(t, first, i64(2))
	expect_task(t, store, "a", .Cancelled, 2, false)
	expect_task(t, store, "b", .Cancelled, 2, false)
	expect_task(t, store, "c", .Cancel_Requested, 1, false)

	second, two := settle_cancelled(store, 2)
	testing.expect_value(t, two, Status.Ok)
	testing.expect_value(t, second, i64(1))
	expect_task(t, store, "c", .Cancelled, 2, false)

	third, three := settle_cancelled(store, 2)
	testing.expect_value(t, three, Status.Ok)
	testing.expect_value(t, third, i64(0))
}

@(private = "file")
expect_next :: proc(t: ^testing.T, store: ^Store, after, task, dispatch: string) {
	job, found, status := next_dispatchable(store, after)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, found, task != "")
	testing.expect_value(t, job.task_id, task)
	testing.expect_value(t, job.dispatch_id, dispatch)
}

@(test)
next_job_follows_id_order :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	for id in ([5]string{"c", "a", "b", "d", "e"}) {add(t, store, id)}
	_, status := cancel(store, "b")
	testing.expect_value(t, status, Status.Ok)
	change(t, store, "UPDATE specialist_tasks SET owner='someone' WHERE task_id='d'")
	change(t, store, "UPDATE specialist_continuations SET payload='{}' WHERE task_id='e'")

	expect_next(t, store, "", "a", "a")
	expect_next(t, store, "a", "c", "c")
	expect_next(t, store, "c", "", "")

	change(t, store, "INSERT INTO specialist_dispatches VALUES('d-a','a','child-a','prepared',0)")
	expect_next(t, store, "", "a", "d-a")
}

@(private = "file")
mark_of :: proc(t: ^testing.T, store: ^Store) -> i64 {
	mark, status := change_mark(store)
	testing.expect_value(t, status, Status.Ok)
	return mark
}

@(test)
change_mark_sees_other_connections :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)

	start := mark_of(t, &f.store)
	_, read := task_read(&f.store, "a")
	testing.expect_value(t, read, Status.Not_Found)
	add(t, &f.store, "a")
	testing.expect_value(t, mark_of(t, &f.store), start)

	add(t, &other, "b")
	changed := mark_of(t, &f.store)
	testing.expect(t, changed != start)
	testing.expect_value(t, mark_of(t, &f.store), changed)
}

@(test)
new_job_is_visible_without_reopening :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)

	expect_next(t, &f.store, "", "", "")
	add(t, &other, "a")
	expect_next(t, &f.store, "", "a", "a")
}

// Fails one allocation of the wrapped allocator, counted from one. Zero fails
// none, so that a dry run gives the number of positions.
@(private)
Failing_Allocator :: struct {
	backing:        mem.Allocator,
	calls, fail_at: int,
}

@(private)
failing_allocator :: proc(f: ^Failing_Allocator) -> mem.Allocator {
	return {failing_proc, f}
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
a_short_list_is_never_returned :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	empty, read := query_texts(store.db, "SELECT ''")
	testing.expect(t, read && len(empty) == 1 && empty[0] == "")
	null, converted := query_texts(store.db, "SELECT NULL")
	testing.expect(t, !converted && len(null) == 0)
	none, found := query_texts(store.db, "SELECT task_id FROM specialist_tasks")
	testing.expect(t, found && len(none) == 0)
}

@(test)
a_failed_row_copy_settles_nothing :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	// More than one growth of the list, and a copy for every id.
	CANCELS :: 64
	for i in 0 ..< CANCELS {
		id := fmt.tprintf("job-%02d", i)
		add(t, store, id)
		_, status := cancel(store, id)
		testing.expect_value(t, status, Status.Ok)
	}
	saved := context.temp_allocator
	dry := Failing_Allocator{backing = saved}
	context.temp_allocator = failing_allocator(&dry)
	ids, listed := query_texts(store.db, "SELECT task_id FROM specialist_tasks ORDER BY task_id")
	context.temp_allocator = saved
	testing.expect(t, listed && len(ids) == CANCELS)
	testing.expect(t, dry.calls > CANCELS)

	before := outbox_count(t, store)
	for position in 1 ..= dry.calls {
		failing := Failing_Allocator{backing = saved, fail_at = position}
		context.temp_allocator = failing_allocator(&failing)
		settled, status := settle_cancelled(store, CANCELS)
		context.temp_allocator = saved
		testing.expect_value(t, status, Status.Store_Failed)
		testing.expect_value(t, settled, i64(0))
	}
	testing.expect_value(t, outbox_count(t, store), before)
	settled, status := settle_cancelled(store, CANCELS)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, settled, i64(CANCELS))
}

@(test)
a_superseded_service_claims_nothing :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	other, opened := open_store(f.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer close_store(&other)
	add(t, store, "a")
	old, first := acquire_lease(store, "service", "old", 5)
	testing.expect_value(t, first, Status.Ok)
	testing.expect_value(t, renew_lease(store, "service", "old", old.generation, 5), Status.Ok)
	// The old coordinator is paused here. Its lease runs out and another takes it.
	change(t, &other, "UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z'")
	new_lease, second := acquire_lease(&other, "service", "new", 5)
	testing.expect_value(t, second, Status.Ok)

	before := outbox_count(t, store)
	for claim in ([2]Lease_Claim{{"service", "old", old.generation}, {"service", "new", old.generation}}) {
		_, status := start_dispatch(store, "a", claim)
		testing.expect_value(t, status, Status.Lease_Held)
	}
	expect_task(t, store, "a", .Queued, 0, false)
	testing.expect_value(t, outbox_count(t, store), before)
	rows, counted := query(store.db, "SELECT count(*) FROM specialist_dispatches", 1)
	testing.expect(t, counted && rows.integers[0] == 0)

	_, claimed := start_dispatch(&other, "a", Lease_Claim{"service", "new", new_lease.generation})
	testing.expect_value(t, claimed, Status.Ok)
	_, again := start_dispatch(&other, "a", Lease_Claim{"service", "new", new_lease.generation})
	testing.expect_value(t, again, Status.Invalid_Transition)
	// An explicit execute needs no lease.
	add(t, store, "b")
	_, explicit := start_dispatch(store, "b")
	testing.expect_value(t, explicit, Status.Ok)
}

@(private = "file", thread_local)
cancel_reads: int

// The cancel state cannot be read from the given read on.
@(private = "file")
unreadable :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	return false, .Store_Failed
}

@(private = "file")
unreadable_after_one :: proc(store: ^Store, task_id: string) -> (bool, Status) {
	cancel_reads += 1
	if cancel_reads > 1 {return false, .Store_Failed}
	return is_cancel_requested(store, task_id)
}

@(private = "file")
started_run :: proc(t: ^testing.T, store: ^Store, id: string) -> Run_Result {
	add(t, store, id)
	start, status := start_dispatch(store, id)
	testing.expect_value(t, status, Status.Ok)
	return {dispatch_id = id, task_id = id, running_version = start.running_version, succeeded = true}
}

@(test)
an_unreadable_state_records_no_failure :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	before := outbox_count(t, store)

	end, status := settle_run(store, run, unreadable)
	testing.expect_value(t, end, Run_End.Broken)
	testing.expect_value(t, status, Status.Store_Failed)

	// The finish is refused and the recheck cannot be read.
	cancel_reads = 0
	stale := run
	stale.running_version -= 1
	end, status = settle_run(store, stale, unreadable_after_one)
	testing.expect_value(t, end, Run_End.Broken)
	testing.expect_value(t, status, Status.Store_Failed)

	lost := run
	lost.store_lost = true
	end, _ = settle_run(store, lost)
	testing.expect_value(t, end, Run_End.Broken)

	expect_task(t, store, "a", .Running, run.running_version, true)
	dispatch_is(t, store, "a", .Running)
	testing.expect_value(t, outbox_count(t, store), before)
	// The effect is not claimed a second time.
	_, again := start_dispatch(store, "a")
	testing.expect_value(t, again, Status.Invalid_Transition)
}

@(test)
a_cancel_wins_over_the_finish :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	_, cancelled := cancel(store, "a")
	testing.expect_value(t, cancelled, Status.Ok)
	end, status := settle_run(store, run)
	testing.expect_value(t, end, Run_End.Cancelled)
	testing.expect_value(t, status, Status.Ok)
	expect_task(t, store, "a", .Cancel_Requested, run.running_version + 1, true)
	dispatch_is(t, store, "a", .Recovery_Required)

	plain := started_run(t, store, "b")
	end, status = settle_run(store, plain)
	testing.expect_value(t, end, Run_End.Completed)
	failed := started_run(t, store, "c")
	failed.succeeded = false
	end, status = settle_run(store, failed)
	testing.expect_value(t, end, Run_End.Failed)
	testing.expect_value(t, status, Status.Ok)
	expect_task(t, store, "c", .Failed, failed.running_version + 1, true)
}

@(private = "file")
lock_file :: proc(f: ^Fixture, id: string) -> cstring {
	path, ok := run_lock_path(f.root, id)
	assert(ok)
	return path
}

@(test)
a_fifo_run_lock_is_refused :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	path := lock_file(&f, "a")
	defer _ = posix.unlink(path)
	if !testing.expect(t, posix.mkfifo(path, {.IRUSR, .IWUSR}) == .OK) {return}

	// No reader: a blocking open would never return.
	_, held := hold_run(f.root, "a")
	testing.expect_value(t, held, Run_Hold.Unusable)
	recovered, status := recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Unsafe_Path)
	testing.expect_value(t, recovered, i64(0))
	dispatch_is(t, store, "a", .Running)
	expect_task(t, store, "a", .Running, run.running_version, true)
	left: posix.stat_t
	testing.expect(t, posix.lstat(path, &left) == .OK && posix.S_ISFIFO(left.st_mode))
}

@(test)
a_run_lock_proves_a_live_owner :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	started_run(t, store, "a")
	lock, first := hold_run(f.root, "a")
	testing.expect_value(t, first, Run_Hold.Held)
	_, second := hold_run(f.root, "a")
	testing.expect_value(t, second, Run_Hold.Live)
	recovered, status := recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, recovered, i64(0))
	dispatch_is(t, store, "a", .Running)

	// Abandoned: the file stays and nobody holds it.
	_ = posix.close(lock.fd)
	recovered, status = recover_orphans(store, f.root)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, recovered, i64(1))
	dispatch_is(t, store, "a", .Recovery_Required)
	left: posix.stat_t
	testing.expect(t, posix.lstat(lock.path, &left) != .OK)

	// A release leaves a leaf that another file replaced.
	mine, held := hold_run(f.root, "b")
	testing.expect_value(t, held, Run_Hold.Held)
	path := lock_file(&f, "b")
	testing.expect(t, posix.unlink(path) == .OK)
	other := posix.open(path, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, other >= 0)
	_ = posix.close(other)
	release_run(&mine)
	testing.expect(t, posix.lstat(path, &left) == .OK)
	testing.expect(t, posix.unlink(path) == .OK)
}

// Where the seam keeps the file that hold_run locked, under another name.
@(private = "file", thread_local)
locked_aside: cstring

// Removes the leaf between the lock and the identity check.
@(private = "file")
remove_leaf :: proc(path: cstring) {
	assert(posix.link(path, locked_aside) == .OK)
	assert(posix.unlink(path) == .OK)
}

// The same, and another file takes the name.
@(private = "file")
replace_leaf :: proc(path: cstring) {
	remove_leaf(path)
	other := posix.open(path, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	assert(other >= 0)
	_ = posix.close(other)
}

@(test)
a_lock_on_a_lost_leaf_is_unusable :: proc(t: ^testing.T) {
	f, ok := fixture_open(t)
	if !ok {return}
	defer fixture_close(&f)
	store := &f.store
	run := started_run(t, store, "a")
	path := lock_file(&f, "a")
	locked_aside = strings.clone_to_cstring(strings.concatenate({f.root, "/aside"}, context.temp_allocator), context.temp_allocator)
	defer _ = posix.unlink(path)
	defer _ = posix.unlink(locked_aside)
	for seam, index in ([2]Lock_Seam{replace_leaf, remove_leaf}) {
		_ = posix.unlink(path)
		_ = posix.unlink(locked_aside)
		_, held := hold_run(f.root, "a", seam)
		testing.expect_value(t, held, Run_Hold.Unusable)
		// The descriptor was closed: its lock is free on the file that it named.
		again := posix.open(locked_aside, {.WRONLY, .CLOEXEC}, {})
		if testing.expect(t, again >= 0) {
			testing.expect_value(t, run_flock(i32(again), LOCK_EX | LOCK_NB), i32(0))
			_ = posix.close(again)
		}
		left: posix.stat_t
		// The replacement stays; a missing leaf was created by no one else.
		testing.expect_value(t, posix.lstat(path, &left) == .OK, index == 0)

		_ = posix.unlink(path)
		_ = posix.unlink(locked_aside)
		recovered, status := recover_orphans(store, f.root, seam)
		testing.expect_value(t, status, Status.Unsafe_Path)
		testing.expect_value(t, recovered, i64(0))
		testing.expect_value(t, posix.lstat(path, &left) == .OK, index == 0)
		dispatch_is(t, store, "a", .Running)
		expect_task(t, store, "a", .Running, run.running_version, true)
	}
}
