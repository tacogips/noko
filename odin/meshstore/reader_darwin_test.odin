#+test
#+build darwin
package meshstore

// What a refused open leaves behind and how the peer read counts dead letters.
// The fixtures are those of store_darwin_test.odin.

import "core:fmt"
import "core:log"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
reset_handle_counts :: proc() {
	dirs_held, dirs_closed, dbs_held, dbs_closed = 0, 0, 0, 0
	held_dir = -1
}

// A failed open is inert and released exactly what it took: nothing in it names
// a handle. The number its directory had now belongs to a sentinel, which two
// closes of the refused value must leave alone.
@(private = "file")
refused_open_is_inert :: proc(t: ^testing.T, root: string, mode: Mode, want: Error, dirs, dbs: int) {
	reset_handle_counts()
	c, present, err := open_conn(root, mode)
	testing.expect_value(t, err, want)
	testing.expect(t, !present)
	testing.expect(t, c.db == nil)
	testing.expect_value(t, c.dir, posix.FD(-1))
	testing.expect(t, !c.in_txn)
	testing.expect_value(t, dirs_held, dirs)
	testing.expect_value(t, dirs_closed, dirs)
	testing.expect_value(t, dbs_held, dbs)
	testing.expect_value(t, dbs_closed, dbs)
	if dirs == 0 {
		close_conn(&c)
		return
	}
	held := held_dir
	testing.expect_value(t, posix.fcntl(held, .GETFD), -1)
	null := posix.open("/dev/null", {.WRONLY})
	if !testing.expect(t, null >= 0) {return}
	if null != held {
		testing.expect_value(t, posix.dup2(null, held), held)
		posix.close(null)
	}
	close_conn(&c)
	close_conn(&c)
	one: [1]u8
	testing.expect_value(t, posix.write(held, raw_data(one[:]), 1), 1)
	// Negative control: a value that still named the directory would close the
	// sentinel. It holds no database, so nothing is closed twice.
	stale := Conn{dir = held}
	close_conn(&stale)
	testing.expect_value(t, posix.write(held, raw_data(one[:]), 1), -1)
}

@(test)
a_failed_open_returns_an_inert_value :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root

	// Absence creates nothing: no directory, then a directory and no database.
	refused_open_is_inert(t, root, .Read, .None, 0, 0)
	refused_open_is_inert(t, root, .Write, .None, 0, 0)
	testing.expect(t, posix.mkdir(cpath(root, "/mesh"), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	refused_open_is_inert(t, root, .Read, .None, 1, 0)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cpath(root, "/mesh/mesh.sqlite"), &st) != .OK)

	populate(t, root)
	// After the directory was taken and before SQLite: a mode nothing may use.
	testing.expect(t, posix.chmod(cpath(root, "/mesh/mesh.sqlite"), {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	refused_open_is_inert(t, root, .Read, .Unsafe, 1, 0)
	testing.expect(t, posix.chmod(cpath(root, "/mesh/mesh.sqlite"), {.IRUSR, .IWUSR}) == .OK)

	// After BEGIN: the schema read inside the transaction refuses the version.
	damage(t, root, "PRAGMA user_version=2")
	refused_open_is_inert(t, root, .Read, .Unsupported, 1, 1)
	refused_open_is_inert(t, root, .Write, .Unsupported, 1, 1)
	damage(t, root, "PRAGMA user_version=1")

	// The same root opens normally afterwards, and no lock was left.
	testing.expect_value(t, counts(t, root), POPULATED)
	testing.expect_value(t, peer_remove(root, "remote"), Error.None)
}

// Zero, repeated and unmatched targets around and between the peers, and a
// failure at every statement step, the two final ones included.
@(test)
a_peer_read_merges_grouped_dead_letters :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root
	_, ierr := initialize(root, config("local", .Main), false)
	testing.expect_value(t, ierr, Error.None)
	// Added out of order.
	peers := [?][2]string{{"c-peer", "nodekey:c"}, {"a-peer", "nodekey:a"}, {"b-peer", "nodekey:b"}}
	for peer in peers {
		// A main node needs an address for each of its peers.
		refusal, err := peer_add(root, peer[0], peer[1], .Sub, true, "100.64.0.2:4444")
		testing.expect(t, err == .None && refusal == .None)
	}
	targets := [?]string{"aaaa", "a-peer", "a-peer", "bz", "c-peer", "c-peer", "c-peer", "zz"}
	for target, i in targets {
		seed(t, root, "INSERT INTO dead_letters VALUES(?1,?2,x'00')", fmt.tprintf("k%d", i), target)
	}
	// The bytes of a-peer as a blob are no environment name.
	seed(t, root, "INSERT INTO dead_letters VALUES('blob',x'612d70656572',x'00')")

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	defer peer_fault = 0
	failures := 0
	for point in 1 ..< 32 {
		peer_fault = point
		list, err := read_peers(root, mem.tracking_allocator(&track))
		peer_fault = 0
		if err != .None {
			failures += 1
			testing.expect_value(t, err, Error.IO)
			testing.expect_value(t, len(list.rows), 0)
			testing.expect_value(t, len(track.allocation_map), 0)
			continue
		}
		if testing.expect_value(t, len(list.rows), 3) {
			names := [3]string{"a-peer", "b-peer", "c-peer"}
			letters := [3]i64{2, 0, 3}
			for row, i in list.rows {
				testing.expect_value(t, row.env_id, names[i])
				testing.expect_value(t, row.dead_letters, letters[i])
			}
		}
		peers_destroy(&list)
		break
	}
	// Five groups and their end, three peers and their end.
	testing.expect_value(t, failures, 10)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Virtual machine steps of one statement, which must read no row per peer. A
// correlated plan, a probe or run that did not end and text that could not be
// built give no measure and not ok.
@(private = "file")
uncorrelated_steps :: proc(db: rawptr, sql: cstring, allocator := context.temp_allocator) -> (steps: int, ok: bool) {
	text, joined := strings.concatenate({"EXPLAIN QUERY PLAN ", string(sql)}, allocator)
	if joined != nil {return}
	name, cloned := strings.clone_to_cstring(text, allocator)
	if cloned != nil {return}
	{
		explain, perr := prepare(db, name, nil)
		if perr != .None {return}
		defer sqlite3_finalize(explain)
		lines := 0
		for {
			more, err := next_row(explain)
			if err != .None {return}
			if !more {break}
			detail, verr := col_view(explain, 3)
			if verr != .None || strings.contains(detail, "CORRELATED") {return}
			lines += 1
		}
		if lines == 0 {return}
	}
	stmt, err := prepare(db, sql, nil)
	if err != .None {return}
	defer sqlite3_finalize(stmt)
	for {
		more, step_err := next_row(stmt)
		if step_err != .None {return}
		if !more {break}
	}
	// SQLITE_STMTSTATUS_VM_STEP
	return int(sqlite3_stmt_status(stmt, 4, 0)), true
}

// Refuses one allocation, counted from one, of a probe.
// lifetime: the test owns it while the allocator it backs is in use.
@(private = "file")
Probe_Memory :: struct {
	calls, fail_at: int,
}

@(private = "file")
probe_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Probe_Memory)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		m.calls += 1
		if m.calls == m.fail_at {return nil, .Out_Of_Memory}
	}
	inner := context.temp_allocator
	return inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
a_failed_cost_probe_gives_no_measure :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	_, ierr := initialize(fixture.root, config("local", .Sub), false)
	testing.expect_value(t, ierr, Error.None)
	c, present, err := open_conn(fixture.root, .Read)
	if !testing.expect(t, present && err == .None) {return}
	defer close_conn(&c)

	memory: Probe_Memory
	// The text and its C string.
	for fail_at in 1 ..= 2 {
		memory = {fail_at = fail_at}
		steps, ok := uncorrelated_steps(c.db, DEAD_COUNTS, mem.Allocator{probe_proc, &memory})
		testing.expect(t, !ok)
		testing.expect_value(t, steps, 0)
	}
	memory = {}
	_, measured := uncorrelated_steps(c.db, DEAD_COUNTS, mem.Allocator{probe_proc, &memory})
	testing.expect(t, measured)
	testing.expect_value(t, memory.calls, 2)

	// The plan is read whole, the run fails on its second step.
	LATE :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2) " +
		"SELECT CASE i WHEN 1 THEN 'plausible' ELSE abs(-9223372036854775806-i) END FROM n"
	steps, ok := uncorrelated_steps(c.db, LATE)
	testing.expect(t, !ok)
	testing.expect_value(t, steps, 0)
	_, ok = uncorrelated_steps(c.db, "SELECT (SELECT count(*) FROM dead_letters d WHERE d.target_env=p.env_id) FROM peers p")
	testing.expect(t, !ok)
}

@(test)
grouped_dead_letters_cost_one_pass :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	steps, measured: [2]int
	for size, round in ([]int{200, 400}) {
		fixture: Fixture
		make_fixture(t, &fixture)
		defer drop_fixture(t, &fixture)
		root := fixture.root
		_, ierr := initialize(root, config("local", .Main), false)
		testing.expect_value(t, ierr, Error.None)
		// As many peers as dead letters, one for each.
		seed(t, root, fmt.ctprintf("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d) INSERT INTO peers SELECT printf('p%%05d',i), printf('nodekey:%%05d',i), 'sub' FROM n", size))
		seed(t, root, fmt.ctprintf("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d) INSERT INTO dead_letters SELECT printf('d%%05d',i), printf('p%%05d',i), x'00' FROM n", size))

		{
			c, present, err := open_conn(root, .Read)
			if !testing.expect(t, present && err == .None) {return}
			defer close_conn(&c)
			testing.expect_value(t, exec(c.db, "PRAGMA automatic_index=OFF"), Error.None)
			rows_steps, rows_ok := uncorrelated_steps(c.db, PEER_ROWS)
			count_steps, counts_ok := uncorrelated_steps(c.db, DEAD_COUNTS)
			testing.expect(t, rows_ok && counts_ok)
			measured[round] = rows_steps + count_steps
		}

		peer_steps = 0
		list, err := read_peers(root)
		steps[round] = peer_steps
		testing.expect_value(t, err, Error.None)
		if testing.expect_value(t, len(list.rows), size) {
			for row, i in list.rows {
				testing.expect_value(t, row.env_id, fmt.tprintf("p%05d", i + 1))
				testing.expect_value(t, row.dead_letters, i64(1))
			}
		}
		peers_destroy(&list)
	}
	// Twice the rows: about twice the work, where a scan per peer takes four.
	testing.expectf(t, steps[0] > 0 && steps[1] < 3 * steps[0], "%v", steps)
	testing.expectf(t, measured[0] > 0 && measured[1] < 3 * measured[0], "%v", measured)
}

@(private = "file")
target_is :: proc(t: ^testing.T, root, want: string, loc := #caller_location) {
	got, err := read_target(root)
	testing.expect_value(t, err, Error.None, loc = loc)
	testing.expect_value(t, got, want, loc = loc)
	delete(got)
}

// The target is the first main peer of the current store, however many peers and
// letters there are. It is read with no count and with one peer alive at a time,
// and a listing that cannot be read whole gives no target.
@(test)
a_target_read_streams_the_peers_and_counts_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	peaks: [2]i64
	for size, round in ([]int{200, 400}) {
		fixture: Fixture
		make_fixture(t, &fixture)
		defer drop_fixture(t, &fixture)
		root := fixture.root
		_, ierr := initialize(root, config("local", .Sub), false)
		testing.expect_value(t, ierr, Error.None)
		target_is(t, root, "")
		seed(t, root, fmt.ctprintf("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d) INSERT INTO peers SELECT printf('p%%05d',i), printf('nodekey:%%05d',i), 'main' FROM n", size))
		seed(t, root, fmt.ctprintf("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d) INSERT INTO dead_letters SELECT printf('d%%05d',i), printf('p%%05d',i), x'00' FROM n", size))

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)
		dead_queries = 0
		got, err := read_target(root, a)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, got, "p00001")
		delete(got, a)
		testing.expect_value(t, dead_queries, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		peaks[round] = track.peak_memory_allocated

		// The management listing still counts every letter, with one query.
		list, lerr := read_peers(root)
		testing.expect_value(t, lerr, Error.None)
		testing.expect_value(t, dead_queries, 1)
		if testing.expect_value(t, len(list.rows), size) {
			testing.expect_value(t, list.rows[0].dead_letters, i64(1))
		}
		peers_destroy(&list)
	}
	testing.expect(t, peaks[0] > 0)
	testing.expect_value(t, peaks[1], peaks[0])

	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root
	_, ierr := initialize(root, config("local", .Sub), false)
	testing.expect_value(t, ierr, Error.None)
	for peer in ([][2]string{{"c-main", "nodekey:c"}, {"b-main", "nodekey:b"}}) {
		refusal, err := peer_add(root, peer[0], peer[1], .Main, false, "")
		testing.expect(t, err == .None && refusal == .None)
	}
	target_is(t, root, "b-main")
	refusal, aerr := peer_add(root, "a-main", "nodekey:a", .Main, false, "")
	testing.expect(t, aerr == .None && refusal == .None)
	target_is(t, root, "a-main")
	testing.expect_value(t, peer_remove(root, "a-main"), Error.None)
	target_is(t, root, "b-main")

	// A late step fails: two rows and the end of the listing.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	defer peer_fault = 0
	for point in 1 ..= 3 {
		peer_fault = point
		got, err := read_target(root, mem.tracking_allocator(&track))
		peer_fault = 0
		testing.expect_value(t, err, Error.IO)
		testing.expect_value(t, got, "")
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// A damaged peer after the chosen one refuses the whole read.
	seed(t, root, "UPDATE mesh_peer_addrs SET addr='not an address' WHERE env_id='c-main'")
	got, err := read_target(root, mem.tracking_allocator(&track))
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect_value(t, got, "")
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// quick_check reports one "ok" row and nothing else for a sound store. A further
// row, even "ok", or a step that fails after the first row is not a pass.
@(test)
one_text_row_must_be_the_whole_answer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	_, ierr := initialize(fixture.root, config("local", .Sub), false)
	testing.expect_value(t, ierr, Error.None)
	c, present, err := open_conn(fixture.root, .Read)
	if !testing.expect(t, present && err == .None) {return}
	defer close_conn(&c)
	// The recursion evaluates the second row on the second step only, and abs of
	// the least integer fails there.
	late :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2) " +
		"SELECT CASE i WHEN 1 THEN 'ok' ELSE abs(-9223372036854775806-i) END FROM n"
	cases := [?]struct {
		sql:  cstring,
		same: bool,
		err:  Error,
	} {
		{"SELECT 'ok'", true, .None},
		{"SELECT 'no'", false, .None},
		{"SELECT 'ok' WHERE 0", false, .None},
		{"SELECT 'ok' UNION ALL SELECT 'row 2 missing from index'", false, .None},
		{"SELECT 'ok' UNION ALL SELECT 'ok'", false, .None},
		{late, false, .IO},
	}
	for row in cases {
		same, failed := text_is(c.db, row.sql, "ok")
		testing.expectf(t, same == row.same && failed == row.err, "%s gave %v %v", row.sql, same, failed)
	}
}

// One lookup of the target, with what it checked.
@(private = "file")
checked_target :: proc(t: ^testing.T, root, want: string, failure := Error.None, loc := #caller_location) {
	quick_checks, key_checks = 0, 0
	env, err := read_target(root, context.temp_allocator)
	testing.expect_value(t, err, failure, loc = loc)
	testing.expect_value(t, env, want, loc = loc)
	testing.expect_value(t, quick_checks, 1, loc = loc)
	testing.expect_value(t, key_checks, 1, loc = loc)
}

// Both whole-store checks run for the first snapshot and for every changed one:
// after another writer's commit, a broken foreign key and a replaced file. The
// unchanged reads at H and 2H rows of history are only recorded: a later step may
// reuse evidence for them.
@(test)
a_lookup_checks_every_changed_store :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	own, other: Fixture
	make_fixture(t, &own)
	defer drop_fixture(t, &own)
	make_fixture(t, &other)
	defer drop_fixture(t, &other)
	for pair in ([2][2]string{{own.root, "mmmm"}, {other.root, "zzzz"}}) {
		_, ierr := initialize(pair[0], config("local", .Sub), false)
		testing.expect_value(t, ierr, Error.None)
		refusal, err := peer_add(pair[0], pair[1], "nodekey:first", .Main, false, "")
		testing.expect(t, err == .None && refusal == .None)
	}
	root := own.root
	checked_target(t, root, "mmmm")

	HISTORY :: 200
	for round in 1 ..= 2 {
		seed(t, root, fmt.ctprintf("WITH RECURSIVE n(i) AS (SELECT %d UNION ALL SELECT i+1 FROM n WHERE i<%d) INSERT INTO dead_letters SELECT printf('d%%05d',i), 'mmmm', x'00' FROM n", (round - 1) * HISTORY + 1, round * HISTORY))
		checked_target(t, root, "mmmm")
		for read in 0 ..< 3 {
			quick_checks, key_checks = 0, 0
			env, err := read_target(root, context.temp_allocator)
			testing.expect_value(t, err, Error.None)
			testing.expect_value(t, env, "mmmm")
			log.infof("history %d, unchanged read %d: %d quick and %d key checks", round * HISTORY, read, quick_checks, key_checks)
		}
	}

	refusal, err := peer_add(root, "aaaa", "nodekey:rival", .Main, false, "")
	testing.expect(t, err == .None && refusal == .None)
	checked_target(t, root, "aaaa")

	damage(t, root, "INSERT INTO mesh_peer_addrs VALUES('ghost',NULL)")
	checked_target(t, root, "", .Corrupt)
	damage(t, root, "DELETE FROM mesh_peer_addrs WHERE env_id='ghost'")
	checked_target(t, root, "aaaa")

	testing.expect_value(t, posix.rename(cpath(other.root, "/mesh/mesh.sqlite"), cpath(root, "/mesh/mesh.sqlite")), 0)
	checked_target(t, root, "zzzz")
}
