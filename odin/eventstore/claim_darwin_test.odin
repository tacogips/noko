#+test
#+build darwin
package eventstore

// Native claim store tests over real private directories below
// EVENTSTORE_TEST_ROOT. Every identity and time is synthetic.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
claim_fixtures: int

@(private = "file")
claim_fixture :: proc(t: ^testing.T) -> (root: string, scope: Claim_Scope) {
	testing.expect(t, TEST_ROOT != "", "EVENTSTORE_TEST_ROOT must name a private absolute directory")
	claim_fixtures += 1
	root = fmt.tprintf("%s/claim%d", TEST_ROOT, claim_fixtures)
	made := ev_mkdirat(-2, strings.clone_to_cstring(root, context.temp_allocator), 0o700)
	testing.expect_value(t, made, 0)
	authority, err := claim_store_init(root, "local")
	testing.expect_value(t, err, Claim_Error.None)
	return root, Claim_Scope{instance = "local", authority = authority}
}

@(private = "file")
binding_a :: proc() -> Claim_Binding {
	return Claim_Binding{owner = "a", execution = "exec-a", revision = "r1", generation = 1, deadline = 100, route = .Local}
}

@(private = "file")
start :: proc(t: ^testing.T, root: string, scope: Claim_Scope) {
	receipt, err := claim_initialize(root, scope, Claim_Initialize_Request{request = "init", routine = "routine", owner = "a", execution = "exec-a", revision = "r1", deadline = 100, route = .Local, now = 1})
	defer claim_receipt_destroy(&receipt)
	testing.expect_value(t, err, Claim_Error.None)
	testing.expect_value(t, receipt.outcome, Claim_Outcome.Initialized)
}

@(private = "file")
enqueue :: proc(root: string, scope: Claim_Scope, request: string, expected: Claim_Binding, now: i64 = 2) -> (Claim_Receipt, Claim_Error) {
	return claim_enqueue(root, scope, Claim_Enqueue_Request{request = request, routine = "routine", occurrence = "occ-1", expected = expected, now = now})
}

@(private = "file")
dispatch_request :: proc(request: string, candidate: i64, expected: Claim_Binding, now: i64 = 3) -> Claim_Dispatch_Request {
	return Claim_Dispatch_Request{request = request, routine = "routine", occurrence = "occ-1", candidate = candidate, expected = expected, local_grant = true, now = now}
}

@(private = "file")
transfer_request :: proc(request: string, expected: Claim_Binding, owner, execution: string) -> Claim_Transfer_Request {
	return Claim_Transfer_Request{request = request, routine = "routine", expected = expected, owner = owner, execution = execution, revision = "r2", deadline = 200, route = .Local, authorized = true, now = 4}
}

@(private = "file")
expect_effect :: proc(t: ^testing.T, root: string, scope: Claim_Scope, present: bool, owner: string) {
	view, err := claim_inspect(root, scope, "routine", "occ-1")
	defer claim_view_destroy(&view)
	testing.expect_value(t, err, Claim_Error.None)
	testing.expect_value(t, view.has_winner, present)
	if present {
		testing.expect_value(t, view.winner.owner, owner)
	}
}

@(test)
claim_winner_stays_pinned_and_replay_adds_nothing :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)
	queued, qerr := enqueue(root, scope, "q1", binding_a())
	defer claim_receipt_destroy(&queued)
	testing.expect_value(t, qerr, Claim_Error.None)
	testing.expect_value(t, queued.outcome, Claim_Outcome.Queued)

	won, werr := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, binding_a()))
	defer claim_receipt_destroy(&won)
	testing.expect_value(t, werr, Claim_Error.None)
	testing.expect_value(t, won.outcome, Claim_Outcome.Claimed)
	testing.expect(t, !won.replayed)

	again, aerr := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, binding_a()))
	defer claim_receipt_destroy(&again)
	testing.expect_value(t, aerr, Claim_Error.None)
	testing.expect(t, again.replayed)
	testing.expect_value(t, again.outcome, Claim_Outcome.Claimed)

	changed, cerr := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, binding_a(), 9))
	defer claim_receipt_destroy(&changed)
	testing.expect_value(t, cerr, Claim_Error.Request_Conflict)

	// Expiry after success does not free the slot.
	late, lerr := claim_dispatch(root, scope, dispatch_request("c2", queued.candidate, binding_a(), 500))
	defer claim_receipt_destroy(&late)
	testing.expect_value(t, lerr, Claim_Error.None)
	testing.expect_value(t, late.outcome, Claim_Outcome.Skipped)
	testing.expect_value(t, late.reason, Claim_Reason.Already_Won)

	moved, merr := claim_transfer(root, scope, transfer_request("t1", binding_a(), "b", "exec-b"))
	defer claim_receipt_destroy(&moved)
	testing.expect_value(t, merr, Claim_Error.None)
	successor := moved.binding
	loser, serr := enqueue(root, scope, "q2", successor, 5)
	defer claim_receipt_destroy(&loser)
	testing.expect_value(t, serr, Claim_Error.None)
	testing.expect_value(t, loser.outcome, Claim_Outcome.Skipped)
	testing.expect_value(t, loser.winner.revision, "r1")
	expect_effect(t, root, scope, true, "a")
}

@(test)
claim_transfer_supersedes_the_queued_loser :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)
	queued, qerr := enqueue(root, scope, "q1", binding_a())
	defer claim_receipt_destroy(&queued)
	testing.expect_value(t, qerr, Claim_Error.None)

	// Expiry alone transfers nothing and the exact predecessor still works.
	moved, merr := claim_transfer(root, scope, transfer_request("t1", binding_a(), "b", "exec-b"))
	defer claim_receipt_destroy(&moved)
	testing.expect_value(t, merr, Claim_Error.None)
	testing.expect_value(t, moved.binding.generation, i64(2))

	old, oerr := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, binding_a()))
	defer claim_receipt_destroy(&old)
	testing.expect_value(t, oerr, Claim_Error.None)
	testing.expect_value(t, old.outcome, Claim_Outcome.Superseded)
	testing.expect_value(t, old.binding.owner, "a")
	expect_effect(t, root, scope, false, "")

	second, serr := claim_transfer(root, scope, transfer_request("t2", binding_a(), "c", "exec-c"))
	defer claim_receipt_destroy(&second)
	testing.expect_value(t, serr, Claim_Error.None)
	testing.expect_value(t, second.outcome, Claim_Outcome.Superseded)
}

@(test)
claim_refusals_leave_no_row :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)
	for field in 0 ..< 6 {
		forged := binding_a()
		switch field {
		case 0:
			forged.owner = "x"
		case 1:
			forged.execution = "x"
		case 2:
			forged.revision = "x"
		case 3:
			forged.generation = 2
		case 4:
			forged.deadline = 101
		case 5:
			forged.route = .Remote_Only
		}
		r, err := enqueue(root, scope, "forged", forged)
		claim_receipt_destroy(&r)
		testing.expect_value(t, err, Claim_Error.Unknown_Binding)
	}
	wrong := scope
	wrong.authority[0] ~= 1
	r1, e1 := enqueue(root, wrong, "q1", binding_a())
	claim_receipt_destroy(&r1)
	testing.expect_value(t, e1, Claim_Error.Wrong_Authority)

	same := transfer_request("t1", binding_a(), "a", "exec-b")
	r2, e2 := claim_transfer(root, scope, same)
	claim_receipt_destroy(&r2)
	testing.expect_value(t, e2, Claim_Error.Reused_Identity)

	denied := transfer_request("t2", binding_a(), "b", "exec-b")
	denied.authorized = false
	r3, e3 := claim_transfer(root, scope, denied)
	claim_receipt_destroy(&r3)
	testing.expect_value(t, e3, Claim_Error.Not_Authorized)

	r4, e4 := claim_dispatch(root, scope, dispatch_request("c1", 9, binding_a()))
	claim_receipt_destroy(&r4)
	testing.expect_value(t, e4, Claim_Error.Unknown_Candidate)

	view, verr := claim_inspect(root, scope, "routine", "occ-1", "forged")
	defer claim_view_destroy(&view)
	testing.expect_value(t, verr, Claim_Error.None)
	testing.expect(t, !view.has_record && !view.has_winner && view.queued == 0)
	testing.expect_value(t, view.current.generation, i64(1))
}

@(test)
claim_remote_only_has_no_local_fallback :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)
	narrow := transfer_request("t1", binding_a(), "b", "exec-b")
	narrow.route = .Remote_Only
	moved, merr := claim_transfer(root, scope, narrow)
	defer claim_receipt_destroy(&moved)
	testing.expect_value(t, merr, Claim_Error.None)
	remote := moved.binding
	queued, qerr := enqueue(root, scope, "q1", remote, 5)
	defer claim_receipt_destroy(&queued)
	testing.expect_value(t, qerr, Claim_Error.None)
	r, err := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, remote, 5))
	claim_receipt_destroy(&r)
	testing.expect_value(t, err, Claim_Error.Remote_Only)
	widen := transfer_request("t2", remote, "c", "exec-c")
	r2, e2 := claim_transfer(root, scope, widen)
	claim_receipt_destroy(&r2)
	testing.expect_value(t, e2, Claim_Error.Privilege_Expansion)
	expect_effect(t, root, scope, false, "")
}

@(test)
claim_expiry_includes_the_deadline :: proc(t: ^testing.T) {
	for now in ([?]i64{99, 100, 101}) {
		root, scope := claim_fixture(t)
		start(t, root, scope)
		queued, qerr := enqueue(root, scope, "q1", binding_a())
		defer claim_receipt_destroy(&queued)
		testing.expect_value(t, qerr, Claim_Error.None)
		r, err := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, binding_a(), now))
		defer claim_receipt_destroy(&r)
		testing.expect_value(t, err, Claim_Error.None)
		testing.expect_value(t, r.outcome, Claim_Outcome.Claimed if now < 100 else Claim_Outcome.Skipped)
		expect_effect(t, root, scope, now < 100, "a")
	}
}

@(test)
claim_generation_stops_at_the_signed_maximum :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	h: Handle
	testing.expect_value(t, claim_open(&h, root, .Write), Claim_Error.None)
	seeded := sql_write(h.db, "INSERT INTO bindings(routine,generation,owner,execution,revision,deadline,route) VALUES('routine',?1,'a','exec-a','r1',100,0)", []Arg{max(i64) - 1}, 1)
	testing.expect_value(t, seeded, Error.None)
	close_handle(&h)

	before := binding_a()
	before.generation = max(i64) - 1
	moved, merr := claim_transfer(root, scope, transfer_request("t1", before, "b", "exec-b"))
	defer claim_receipt_destroy(&moved)
	testing.expect_value(t, merr, Claim_Error.None)
	testing.expect_value(t, moved.binding.generation, max(i64))
	r, err := claim_transfer(root, scope, transfer_request("t2", moved.binding, "c", "exec-c"))
	claim_receipt_destroy(&r)
	testing.expect_value(t, err, Claim_Error.Exhausted)
}

@(test)
claim_busy_cancel_and_bad_rows_fail_closed :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)

	holder: Handle
	testing.expect_value(t, claim_open(&holder, root, .Write), Claim_Error.None)
	r1, e1 := enqueue(root, scope, "q1", binding_a())
	claim_receipt_destroy(&r1)
	testing.expect_value(t, e1, Claim_Error.Busy)
	close_handle(&holder)

	request_cancel()
	r2, e2 := enqueue(root, scope, "q1", binding_a())
	claim_receipt_destroy(&r2)
	clear_cancel()
	testing.expect_value(t, e2, Claim_Error.Cancelled)

	testing.expect_value(t, claim_open(&holder, root, .Write), Claim_Error.None)
	testing.expect_value(t, sql_execute(holder.db, "UPDATE bindings SET owner='not valid'"), Error.None)
	close_handle(&holder)
	r3, e3 := enqueue(root, scope, "q1", binding_a())
	claim_receipt_destroy(&r3)
	testing.expect_value(t, e3, Claim_Error.Corrupt)
}

// IDS holds one maximum-length ID per letter: a, b and c for the first
// binding, d, e and f for the second.
@(private = "file")
fill_ids :: proc(ids: ^[6][ID_MAX]u8) {
	for &id, i in ids^ {
		for &c in id {
			c = 'a' + u8(i)
		}
	}
}

// The three strings of b are the expected IDs and lie back to back in backing,
// starting at offset.
@(private = "file")
expect_owned :: proc(t: ^testing.T, b: Claim_Binding, backing: []u8, offset, first: int, loc := #caller_location) {
	for text, i in ([3]string{b.owner, b.execution, b.revision}) {
		testing.expect_value(t, len(text), ID_MAX, loc = loc)
		testing.expect(t, raw_data(text) == raw_data(backing[offset + i * ID_MAX:]), "string is not in its place in backing", loc = loc)
		for j in 0 ..< len(text) {
			if text[j] != 'a' + u8(first + i) {
				testing.expect_value(t, text[j], 'a' + u8(first + i), loc = loc)
				break
			}
		}
	}
}

@(test)
claim_copied_bindings_outlive_their_rows :: proc(t: ^testing.T) {
	ids: [6][ID_MAX]u8
	fill_ids(&ids)
	first := Claim_Row{found = true, lens = {ID_MAX, ID_MAX, ID_MAX}, generation = 7, deadline = 100, route = .Local}
	second := Claim_Row{found = true, lens = {ID_MAX, ID_MAX, ID_MAX}, generation = 8, deadline = 200, route = .Remote_Only}
	for i in 0 ..< 3 {
		first.ids[i] = ids[i]
		second.ids[i] = ids[3 + i]
	}
	backing: [CLAIM_BACKING]u8
	used := 0
	a := claim_copy_binding(backing[:], &used, &first)
	testing.expect_value(t, used, 3 * ID_MAX)
	b := claim_copy_binding(backing[:], &used, &second)
	testing.expect_value(t, used, CLAIM_BACKING)

	// Reusing both rows changes no copied byte or scalar.
	mem.set(&first, 'z', size_of(first))
	second = {}
	expect_owned(t, a, backing[:], 0, 0)
	expect_owned(t, b, backing[:], 3 * ID_MAX, 3)
	testing.expect_value(t, a.generation, i64(7))
	testing.expect_value(t, a.deadline, i64(100))
	testing.expect_value(t, a.route, Claim_Route.Local)
	testing.expect_value(t, b.generation, i64(8))
	testing.expect_value(t, b.deadline, i64(200))
	testing.expect_value(t, b.route, Claim_Route.Remote_Only)
}

@(test)
claim_results_own_maximum_length_bindings :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	ids: [6][ID_MAX]u8
	fill_ids(&ids)
	first := Claim_Binding{string(ids[0][:]), string(ids[1][:]), string(ids[2][:]), 1, 100, .Local}

	made, ierr := claim_initialize(root, scope, Claim_Initialize_Request{request = "init", routine = "routine", owner = first.owner, execution = first.execution, revision = first.revision, deadline = 100, route = .Local, now = 1})
	defer claim_receipt_destroy(&made)
	testing.expect_value(t, ierr, Claim_Error.None)
	queued, qerr := enqueue(root, scope, "q1", first)
	defer claim_receipt_destroy(&queued)
	testing.expect_value(t, qerr, Claim_Error.None)
	won, werr := claim_dispatch(root, scope, dispatch_request("c1", queued.candidate, first))
	defer claim_receipt_destroy(&won)
	testing.expect_value(t, werr, Claim_Error.None)
	moved, merr := claim_transfer(root, scope, Claim_Transfer_Request{request = "t1", routine = "routine", expected = first, owner = string(ids[3][:]), execution = string(ids[4][:]), revision = string(ids[5][:]), deadline = 200, route = .Remote_Only, authorized = true, now = 4})
	defer claim_receipt_destroy(&moved)
	testing.expect_value(t, merr, Claim_Error.None)

	// The successor loses to the committed winner, so both bindings are filled.
	// The second round is the replay of the same request.
	successor := Claim_Binding{string(ids[3][:]), string(ids[4][:]), string(ids[5][:]), 2, 200, .Remote_Only}
	lost, lerr := enqueue(root, scope, "q2", successor, 5)
	defer claim_receipt_destroy(&lost)
	testing.expect_value(t, lerr, Claim_Error.None)
	again, aerr := enqueue(root, scope, "q2", successor, 5)
	defer claim_receipt_destroy(&again)
	testing.expect_value(t, aerr, Claim_Error.None)
	testing.expect(t, !lost.replayed && again.replayed)
	view, verr := claim_inspect(root, scope, "routine", "occ-1")
	defer claim_view_destroy(&view)
	testing.expect_value(t, verr, Claim_Error.None)

	// Overwriting every input leaves the results unchanged.
	mem.set(&ids, 'z', size_of(ids))
	for r in ([?]^Claim_Receipt{&lost, &again}) {
		testing.expect(t, r.has_winner)
		expect_owned(t, r.binding, r.backing, 0, 3)
		expect_owned(t, r.winner, r.backing, 3 * ID_MAX, 0)
		testing.expect_value(t, r.binding.generation, i64(2))
		testing.expect_value(t, r.binding.deadline, i64(200))
		testing.expect_value(t, r.binding.route, Claim_Route.Remote_Only)
		testing.expect_value(t, r.winner.generation, i64(1))
		testing.expect_value(t, r.winner.deadline, i64(100))
		testing.expect_value(t, r.winner.route, Claim_Route.Local)
	}
	testing.expect(t, view.has_winner)
	expect_owned(t, view.current, view.backing, 0, 3)
	expect_owned(t, view.winner, view.backing, 3 * ID_MAX, 0)
	testing.expect_value(t, view.current.generation, i64(2))
	testing.expect_value(t, view.current.deadline, i64(200))
	testing.expect_value(t, view.current.route, Claim_Route.Remote_Only)
	testing.expect_value(t, view.winner.generation, i64(1))
	testing.expect_value(t, view.winner.deadline, i64(100))
	testing.expect_value(t, view.winner.route, Claim_Route.Local)

	// Destroying one result leaves another intact.
	claim_receipt_destroy(&lost)
	expect_owned(t, again.binding, again.backing, 0, 3)
}

@(test)
claim_store_persists_its_application_id_and_refuses_others :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)

	h: Handle
	testing.expect_value(t, claim_open(&h, root, .Write), Claim_Error.None)
	testing.expect_value(t, sql_expect(h.db, "PRAGMA application_id", CLAIM_APPLICATION_ID), Error.None)
	// Bytes 68 to 71 of the database header hold the identifier, big-endian.
	fd, _ := open_leaf(h.root_fd, CLAIM_DB_LEAF, O_RDONLY)
	header: [72]u8
	testing.expect(t, fd >= 0 && ev_read(fd, &header[0], len(header)) == len(header))
	ev_close(fd)
	testing.expect_value(t, string(header[68:72]), "NKCL")
	testing.expect_value(t, sql_execute(h.db, "PRAGMA application_id=1313555798"), Error.None)
	close_handle(&h)

	view, verr := claim_inspect(root, scope, "routine", "occ-1")
	claim_view_destroy(&view)
	testing.expect_value(t, verr, Claim_Error.Corrupt)
	r, err := enqueue(root, scope, "q1", binding_a())
	claim_receipt_destroy(&r)
	testing.expect_value(t, err, Claim_Error.Corrupt)
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
open_descriptors :: proc() -> int {
	count := 0
	for fd in i32(0) ..< 256 {
		if ev_fcntl(fd, 1) != -1 { // F_GETFD
			count += 1
		}
	}
	return count
}

@(test)
claim_releases_memory_and_descriptors :: proc(t: ^testing.T) {
	root, scope := claim_fixture(t)
	start(t, root, scope)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	before := open_descriptors()

	refused, rerr := claim_enqueue(root, scope, Claim_Enqueue_Request{request = "q1", routine = "routine", occurrence = "occ-1", expected = binding_a(), now = 2}, runtime.Allocator{procedure = refuse_allocation})
	claim_receipt_destroy(&refused)
	testing.expect_value(t, rerr, Claim_Error.Out_Of_Memory)

	queued, qerr := claim_enqueue(root, scope, Claim_Enqueue_Request{request = "q1", routine = "routine", occurrence = "occ-1", expected = binding_a(), now = 2}, mem.tracking_allocator(&track))
	testing.expect_value(t, qerr, Claim_Error.None)
	testing.expect(t, !queued.replayed, "the refused call recorded nothing")
	claim_receipt_destroy(&queued)

	view, verr := claim_inspect(root, scope, "routine", "occ-1", "q1", mem.tracking_allocator(&track))
	testing.expect_value(t, verr, Claim_Error.None)
	testing.expect(t, view.has_record && view.queued == 1)
	claim_view_destroy(&view)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
	testing.expect_value(t, open_descriptors(), before)
}
