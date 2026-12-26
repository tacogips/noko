#+test
#+build darwin
package meshserve

// Which main peer a queued record is addressed to, and what the lookup asks of
// memory. The fixtures are those of fake_darwin_test.odin and run_darwin_test.odin.

import store "../meshstore"
import "core:mem"
import "core:testing"

@(private = "file")
target_of :: proc(t: ^testing.T, root, key: string) -> string {
	db, err := open_db(root)
	if !testing.expect_value(t, err, store.Error.None) {return ""}
	defer close_db(db)
	stmt, perr := prepare(db, "SELECT target_env FROM outbox WHERE message_key = ?1", {key})
	if !testing.expect_value(t, perr, store.Error.None) {return ""}
	defer sqlite3_finalize(stmt)
	if !testing.expect_value(t, sqlite3_step(stmt), 100) {return ""}
	// column returns its own temporary copy.
	text, copied := column(stmt, 0)
	testing.expect(t, copied)
	return text
}

// Admission and settlement address the first main peer as it stands at that
// moment, and a damaged peer listing lets neither happen.
@(test)
records_follow_the_current_main_peer :: proc(t: ^testing.T) {
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	fake := Fake{accept = true, view = .Live}
	defer fake_release(&fake)
	s := fake_server(&f, &fake, 1)
	for peer in ([][2]string{{"m-two", "nodekey:two"}, {"m-one", "nodekey:one"}}) {
		refusal, err := store.peer_add(f.root, peer[0], peer[1], .Main, false, "")
		testing.expect(t, err == .None && refusal == .None)
	}
	testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
	testing.expect_value(t, target_of(t, f.root, "sub-task:t-1"), "m-one")
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)

	testing.expect_value(t, store.peer_remove(f.root, "m-one"), store.Error.None)
	fake.view, fake.state, fake.answer, fake.live, fake.finished = .Settled, "Completed", "done", 0, true
	testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
	testing.expect_value(t, target_of(t, f.root, "sub-result:t-1"), "m-two")

	// A listing that cannot be read whole admits nothing.
	damaged, derr := open_db(f.root)
	if !testing.expect_value(t, derr, store.Error.None) {return}
	testing.expect_value(t, run(damaged, "UPDATE mesh_peer_addrs SET addr='not an address' WHERE env_id='m-two'"), store.Error.None)
	testing.expect_value(t, run(damaged, "COMMIT"), store.Error.None)
	close_db(damaged)
	testing.expect_value(t, post(&s, "/sub/task", TASK_TWO).status, 500)
	testing.expect_value(t, fake.starts, 1)
	_, found := phase_of(t, f.root, "t-2")
	testing.expect(t, !found)
	free_all(context.temp_allocator)
}

// Sums every byte that is asked of an allocator. Nothing given back lowers the
// sum, as in an arena.
@(private = "file")
Summing :: struct {
	backing: mem.Allocator,
	bytes:   int,
}

@(private = "file")
summing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Summing)(data)
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err == nil {s.bytes += size}
	}
	return bytes, err
}

// The service arena is reset only between requests and passes, so a lookup may
// leave in it the paths and the chosen id, never the peers.
@(test)
a_target_lookup_asks_the_arena_for_no_peer_row :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	f: Mesh_Fixture
	if !mesh_fixture(t, &f) {return}
	defer mesh_done(&f)
	sizes: [2]int
	// One root for both rounds: its path has one length.
	for span, round in ([2][2]int{{1, 200}, {201, 400}}) {
		db, err := open_db(f.root)
		if !testing.expect_value(t, err, store.Error.None) {return}
		seeded := run(db, "WITH RECURSIVE n(i) AS (SELECT ?1 UNION ALL SELECT i+1 FROM n WHERE i<?2) INSERT INTO peers SELECT printf('p%05d',i), printf('nodekey:%05d',i), 'main' FROM n", i64(span[0]), i64(span[1]))
		testing.expect_value(t, seeded, store.Error.None)
		testing.expect_value(t, run(db, "COMMIT"), store.Error.None)
		close_db(db)

		saved := context.temp_allocator
		sum := Summing{backing = saved}
		context.temp_allocator = {summing_proc, &sum}
		target, terr := result_target(f.root)
		context.temp_allocator = saved
		testing.expect_value(t, terr, store.Error.None)
		testing.expect_value(t, target, "p00001")
		sizes[round] = sum.bytes
	}
	testing.expect(t, sizes[0] > 0)
	testing.expect_value(t, sizes[1], sizes[0])
}

// One refused allocation of a lookup: the chosen id while the peers are read
// (the third one, after the environment and peer id of the only peer), or its
// copy for the caller.
@(private = "file")
Refused_Lookup :: struct {
	rows: bool,
	left: int,
}

// Nothing is admitted, inspected or settled for a lookup that did not fit, and
// the retry addresses the main peer.
@(test)
a_target_that_does_not_fit_changes_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	defer target_rows, target_copy = {}, {}
	for refused in ([2]Refused_Lookup{{true, 2}, {false, 0}}) {
		f: Mesh_Fixture
		if !mesh_fixture(t, &f) {return}
		defer mesh_done(&f)
		fake := Fake{accept = true, view = .Live}
		defer fake_release(&fake)
		s := fake_server(&f, &fake, 1)
		refusal, perr := store.peer_add(f.root, "m-one", "nodekey:one", .Main, false, "")
		testing.expect(t, perr == .None && refusal == .None)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)

		failing := Fail_Once{backing = refused.rows ? mem.tracking_allocator(&track) : context.temp_allocator, left = refused.left}
		if refused.rows {target_rows = {fail_once, &failing}} else {target_copy = {fail_once, &failing}}
		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 500)
		target_rows, target_copy = {}, {}
		testing.expect(t, failing.failed, "the refusal did not happen")
		testing.expect_value(t, len(track.allocation_map), 0)
		_, found := phase_of(t, f.root, "t-1")
		testing.expect(t, !found)
		testing.expect_value(t, outbox_row(t, f.root, "sub-task:t-1"), "")
		testing.expect_value(t, fake.starts, 0)

		testing.expect_value(t, post(&s, "/sub/task", TASK_ONE).status, 201)
		testing.expect_value(t, target_of(t, f.root, "sub-task:t-1"), "m-one")
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, fake.starts, 1)

		// The drone has ended, and reconciliation may not even ask it.
		fake.view, fake.state, fake.answer, fake.live, fake.finished = .Settled, "Completed", "done", 0, true
		inspects := fake.inspects
		failing = Fail_Once{backing = refused.rows ? mem.tracking_allocator(&track) : context.temp_allocator, left = refused.left}
		if refused.rows {target_rows = {fail_once, &failing}} else {target_copy = {fail_once, &failing}}
		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.Out_Of_Memory)
		target_rows, target_copy = {}, {}
		testing.expect(t, failing.failed, "the refusal did not happen")
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, fake.inspects, inspects)
		testing.expect_value(t, fake.starts, 1)
		running, _ := phase_of(t, f.root, "t-1")
		testing.expect_value(t, running, Phase.Running)
		testing.expect_value(t, outbox_row(t, f.root, "sub-result:t-1"), "")

		testing.expect_value(t, agent_pass(&s, false, true).err, store.Error.None)
		testing.expect_value(t, target_of(t, f.root, "sub-result:t-1"), "m-one")
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}
