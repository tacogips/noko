#+test
#+build darwin
package specialisthost

// Rows are synthetic. TMPDIR must have no ancestor that others can write, as
// open_store refuses such a root; the gate supplies a private one.

import sp "../specialist"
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
