#+test

#+build darwin
package imagenative

import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

foreign import observer_test_libc "system:c"
foreign observer_test_libc {
	@(private = "file", link_name = "fsetxattr")
	observer_test_setxattr :: proc "c" (fd: i32, name: cstring, value: rawptr, size: uint, position: u32, options: i32) -> i32 ---
}

@(private = "file")
OBSERVER_TEST_BYTES :: "inert seal"
@(private = "file")
OBSERVER_TEST_TICKET :: "org.noko.read-observer-test"

@(private = "file")
Observer_Test_Fixture :: struct {
	path: string,
	root: ^os.File,
	fd: posix.FD,
	request: Held_Tree_File_Request,
}

@(private = "file")
observer_test_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if scope == (^Held_Metadata_Scope)(data)^ else .Authority
}

@(private = "file")
observer_test_init :: proc(t: ^testing.T, f: ^Observer_Test_Fixture, ticket: bool) -> bool {
	f.fd = -1
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp("", "noko-read-observer-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	root, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	f.root = root
	parent := posix.FD(os.fd(root))
	stat: posix.stat_t
	if !testing.expect_value(t, posix.fstat(parent, &stat), .OK) do return false
	id := held_tree_identity(stat).id
	scope := Held_Metadata_Scope{root = id, parent = id, slot = "Seal", kind = .File}
	scope.run[0], scope.attempt[0], scope.request[0] = 1, 2, 3
	// lifetime: the inert creation fixture borrows scope synchronously.
	fd, pin, failure := held_metadata_capture_create(parent, parent, scope, {&scope, observer_test_current})
	f.fd = fd
	if !testing.expect(t, fd >= 0 && failure == {}) do return false
	payload := transmute([]u8)string(OBSERVER_TEST_BYTES)
	if !testing.expect_value(t, posix.write(fd, raw_data(payload), uint(len(payload))), len(payload)) do return false
	f.request = {
		parent = parent, leaf = "Seal", id = pin.identity.id, identity = pin.identity,
		kind = .Seal, mode = 0o600, max_bytes = dd.MAX_RECORD_BYTES,
		content = {u64(len(payload)), held_tree_hash(payload)},
		scope = scope, policy = .Creation_Pin, creation = pin, ticket = {mode = .No_Ticket},
	}
	if ticket {
		ticket_bytes := [?]u8{1, 2, 3, 4}
		if !testing.expect_value(t, observer_test_setxattr(i32(fd), OBSERVER_TEST_TICKET, raw_data(ticket_bytes[:]), len(ticket_bytes), 0, 0), 0) {
			return false
		}
		f.request.ticket = {.Required, scope.slot, OBSERVER_TEST_TICKET}
		f.request.ticket_check = {.Pinned, {len(ticket_bytes), held_tree_hash(ticket_bytes[:])}}
	}
	return true
}

@(private = "file")
observer_test_destroy :: proc(t: ^testing.T, f: ^Observer_Test_Fixture) {
	if f.fd >= 0 do testing.expect_value(t, posix.close(f.fd), .OK)
	if f.root != nil do testing.expect_value(t, os.close(f.root), nil)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path, context.allocator)
	}
}

@(private = "file")
Observer_Test_Checks :: struct {
	latch, veto: Engine_Outcome,
	high_water: u64,
	locals, polls, veto_at: int,
	probe_at: int,
	probe_fd: posix.FD,
	probe_id: dd.Root_ID,
}

@(private = "file")
observer_test_local :: proc(data: rawptr, _: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Observer_Test_Checks)(data)
	s.locals += 1
	if s.locals == s.probe_at {
		stat: posix.stat_t
		if posix.fstat(s.probe_fd, &stat) == .OK do s.probe_id = held_tree_identity(stat).id
	}
	return 1, s.veto if s.locals == s.veto_at else engine_ok()
}

@(private = "file")
observer_test_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Observer_Test_Checks)(data)
	s.polls += 1
	return boundary.grant, 1, engine_ok()
}

@(private = "file")
observer_test_checks :: proc(s: ^Observer_Test_Checks, c: ^Read_Checks) {
	s^ = {latch = engine_ok(), high_water = 1, veto = engine_refuse(.Timeout)}
	boundary := Engine_Boundary{grant = {operation = .Verify, namespace = .Fixture, deadline = 1000}, step = .Observe_Candidate}
	boundary.grant.nonce[0] = 1
	// lifetime: each stationary fixture outlives its worker and checks.
	c^ = {
		data = s, boundary = boundary, local = observer_test_local, poll = observer_test_poll,
		high_water = &s.high_water, sampled = 1, failure = &s.latch,
	}
}

@(private = "file")
Observer_Test_Memory :: struct {
	backing: mem.Allocator,
	allocs, frees, live, fail_at, fail_free_size, failed_frees: int,
}

@(private = "file")
observer_test_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Observer_Test_Memory)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		s.allocs += 1
		if s.allocs == s.fail_at do return nil, .Out_Of_Memory
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, location)
	if err != .None do return bytes, err
	if allocating do s.live += 1
	if mode == .Free && old != nil {
		s.frees += 1
		s.live -= 1
		if old_size == s.fail_free_size && s.fail_free_size > 0 {
			// Free the real fixture allocation exactly once and report uncertainty.
			s.failed_frees += 1
			return nil, .Invalid_Argument
		}
	}
	return bytes, err
}

@(private = "file")
observer_test_refused :: proc(
	t: ^testing.T, got: Held_Tree_File_Observation, failure, expected: Held_Tree_Failure,
) {
	testing.expect_value(t, failure, expected)
	testing.expect(t, got.bytes == nil && got.id == {} && got.length == 0 && got.digest == {})
}

@(test)
read_observer_native_callback_parity_and_reuse :: proc(t: ^testing.T) {
	for ticket in ([?]bool{false, true}) {
		f: Observer_Test_Fixture
		defer observer_test_destroy(t, &f)
		if !observer_test_init(t, &f, ticket) do return
		request := f.request
		legacy := Held_Observer{allocator = context.allocator}
		defer testing.expect_value(t, held_observer_release(&legacy, {}), Held_Tree_Failure{})
		want, legacy_err := held_observer_file(&legacy, request)
		if !testing.expect(t, legacy_err == {} && string(want.bytes) == OBSERVER_TEST_BYTES) do return

		s: Observer_Test_Checks
		c: Read_Checks
		observer_test_checks(&s, &c)
		memory := Observer_Test_Memory{backing = context.allocator}
		working: Held_Observer
		// lifetime: working and memory remain stationary through the last borrow.
		callback := read_observer_init(&working, &c, {observer_test_memory, &memory}, false)
		defer testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})
		allocations := 2 if ticket else 1
		for i in 1..=2 {
			// Force the next check across its existing unit allowance. Neither
			// worker init nor callback entry may replace or reset the check record.
			c.units = 4096
			got, failure := callback.observe(callback.data, request)
			testing.expect_value(t, failure, Held_Tree_Failure{})
			testing.expect(t, got.id == want.id && got.length == want.length && got.digest == want.digest)
			testing.expect_value(t, string(got.bytes), string(want.bytes))
			testing.expect_value(t, s.polls, i)
			testing.expect(t, c.units > 0 && working.checks == &c && !c.stopped)
			testing.expect_value(t, memory.allocs, i * allocations)
			testing.expect_value(t, memory.live, 1)
			testing.expect_value(t, posix.lseek(f.fd, 0, .CUR), posix.off_t(len(OBSERVER_TEST_BYTES)))
			testing.expect_value(t, f.request, request)
		}
		checks := s.locals
		testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})
		testing.expect_value(t, s.locals, checks)
		testing.expect_value(t, memory.live, 0)
		testing.expect_value(t, memory.frees, 2 * allocations)
	}
}

@(test)
read_observer_native_veto_at_every_local_cut :: proc(t: ^testing.T) {
	for ticket in ([?]bool{false, true}) {
		f: Observer_Test_Fixture
		defer observer_test_destroy(t, &f)
		if !observer_test_init(t, &f, ticket) do return
		s: Observer_Test_Checks
		c: Read_Checks
		memory := Observer_Test_Memory{backing = context.allocator}
		working: Held_Observer
		observer_test_checks(&s, &c)
		// lifetime: working and memory remain stationary through each synchronous callback.
		callback := read_observer_init(&working, &c, {observer_test_memory, &memory}, false)
		_, clean := callback.observe(callback.data, f.request)
		cuts := s.locals
		clean = read_observer_release(&working, clean)
		if !testing.expect(t, clean == {} && cuts > 10 && memory.live == 0) do return

		for cut in 1..=cuts {
			observer_test_checks(&s, &c)
			s.veto_at = cut
			s.veto = Engine_Outcome{.Unknown, .Authority, .None} if cut % 2 == 0 else engine_refuse(.Timeout)
			memory.allocs, memory.frees = 0, 0
			got, failure := callback.observe(callback.data, f.request)
			observer_test_refused(t, got, failure, {primary = .Invalid})
			testing.expect(t, c.stopped && working.retained.bytes == nil)
			testing.expect_value(t, s.latch, s.veto)
			testing.expect_value(t, s.locals, cut)
			testing.expect_value(t, memory.live, 0)
			testing.expect_value(t, memory.allocs, memory.frees)

			allocs := memory.allocs
			got, failure = callback.observe(callback.data, f.request)
			observer_test_refused(t, got, failure, {primary = .Invalid})
			testing.expect_value(t, s.locals, cut)
			testing.expect_value(t, memory.allocs, allocs)
			testing.expect_value(t, s.latch, s.veto)
		}
	}
}

@(test)
read_observer_native_refusal_and_local_failure_order :: proc(t: ^testing.T) {
	f: Observer_Test_Fixture
	defer observer_test_destroy(t, &f)
	if !observer_test_init(t, &f, true) do return
	s: Observer_Test_Checks
	c: Read_Checks
	working: Held_Observer
	observer_test_checks(&s, &c)
	callback := read_observer_init(&working, &c, context.allocator, false)
	defer testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})

	req := f.request
	req.leaf = "../Seal"
	req.id = {}
	req.ticket_check = {}
	s.veto_at = 1
	got, failure := callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Invalid})
	req.leaf = f.request.leaf
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Identity})
	req.id = f.request.id
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Pin})
	testing.expect(t, s.locals == 0 && !c.stopped && s.latch == engine_ok())

	req = f.request
	req.parent = f.fd // existing regular file, wrong parent type
	s.veto_at = 2
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Identity})
	testing.expect(t, s.locals == 1 && !c.stopped && s.latch == engine_ok())

	observer_test_checks(&s, &c)
	s.veto_at = 6 // after successful parent checks, the name lookup fails
	req = f.request
	req.leaf, req.scope.slot = "Missing", "Missing"
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Membership})
	testing.expect(t, s.locals == 5 && !c.stopped && s.latch == engine_ok())

	req = f.request
	req.content.digest[0] ~= 1
	observer_test_checks(&s, &c)
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Pin})
	cuts := s.locals
	observer_test_checks(&s, &c)
	s.veto_at = cuts + 1
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Pin})
	testing.expect(t, s.locals == cuts && !c.stopped && s.latch == engine_ok())

	observer_test_checks(&s, &c)
	s.veto_at = 1
	callback = read_observer_init(&working, &c, context.allocator, true)
	got, failure = callback.observe(callback.data, f.request)
	observer_test_refused(t, got, failure, {primary = .Pin})
	req = f.request
	req.policy, req.creation = .Absence_Only, {}
	got, failure = callback.observe(callback.data, req)
	observer_test_refused(t, got, failure, {primary = .Pin})
	testing.expect(t, s.locals == 0 && !c.stopped)

	callback = read_observer_init(&working, nil, context.allocator, false)
	got, failure = callback.observe(callback.data, f.request)
	observer_test_refused(t, got, failure, {primary = .Invalid})
}

@(test)
read_observer_native_closes_independent_descriptor :: proc(t: ^testing.T) {
	f: Observer_Test_Fixture
	defer observer_test_destroy(t, &f)
	if !observer_test_init(t, &f, false) do return

	for veto in ([?]bool{false, true}) {
		// Run with one test thread in the private process. dup identifies the
		// lowest free descriptor without taking ownership of the observer's fd.
		next := posix.dup(f.fd)
		if !testing.expect(t, next >= 0) do return
		if !testing.expect_value(t, posix.close(next), .OK) do return
		s: Observer_Test_Checks
		c: Read_Checks
		observer_test_checks(&s, &c)
		// The open return check follows the parent fd and uid brackets,
		// named stat bracket and open attempt.
		s.probe_at, s.probe_fd = 8, next
		if veto do s.veto_at = s.probe_at
		working: Held_Observer
		callback := read_observer_init(&working, &c, context.allocator, false)
		defer testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})
		got, failure := callback.observe(callback.data, f.request)
		testing.expect_value(t, s.probe_id, f.request.id)
		if veto {
			observer_test_refused(t, got, failure, {primary = .Invalid})
			testing.expect_value(t, s.locals, s.probe_at)
		} else {
			testing.expect(t, failure == {} && string(got.bytes) == OBSERVER_TEST_BYTES)
		}
		stat: posix.stat_t
		status := posix.fstat(next, &stat)
		reason := posix.errno()
		testing.expect(t, status != .OK && reason == .EBADF)
		testing.expect_value(t, posix.fstat(f.fd, &stat), .OK)
		testing.expect_value(t, posix.fstat(f.request.parent, &stat), .OK)
	}
}

@(test)
read_observer_native_allocation_and_cleanup_order :: proc(t: ^testing.T) {
	f: Observer_Test_Fixture
	defer observer_test_destroy(t, &f)
	if !observer_test_init(t, &f, true) do return
	s: Observer_Test_Checks
	c: Read_Checks
	memory := Observer_Test_Memory{backing = context.allocator}
	working: Held_Observer
	// lifetime: the allocator state outlives retained bytes.
	callback := read_observer_init(&working, &c, {observer_test_memory, &memory}, false)
	defer testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})
	for at in 1..=2 {
		observer_test_checks(&s, &c)
		memory.allocs, memory.fail_at = 0, at
		got, failure := callback.observe(callback.data, f.request)
		observer_test_refused(t, got, failure, {primary = .Allocation})
		cuts := s.locals
		observer_test_checks(&s, &c)
		s.veto_at = cuts + 1
		memory.allocs = 0
		got, failure = callback.observe(callback.data, f.request)
		observer_test_refused(t, got, failure, {primary = .Allocation})
		testing.expect(t, memory.allocs == at && memory.live == 0 && s.locals == cuts && !c.stopped)
	}

	memory.fail_at = 0
	for free_size in ([?]int{len(OBSERVER_TEST_BYTES), size_of(Held_Metadata_Scratch)}) {
		memory.fail_free_size, memory.failed_frees = free_size, 0
		observer_test_checks(&s, &c)
		req := f.request
		req.content.digest[0] ~= 1
		got, failure := callback.observe(callback.data, req)
		observer_test_refused(t, got, failure, {primary = .Pin, cleanup = .IO})
		testing.expect(t, !c.stopped && s.latch == engine_ok() && memory.live == 0 && memory.failed_frees == 1)
	}

	// A failed scratch release skips the final publication check.
	memory.fail_free_size = 0
	observer_test_checks(&s, &c)
	_, failure := callback.observe(callback.data, f.request)
	if !testing.expect_value(t, failure, Held_Tree_Failure{}) do return
	last := s.locals
	testing.expect_value(t, read_observer_release(&working, {}), Held_Tree_Failure{})
	memory.fail_free_size = size_of(Held_Metadata_Scratch)
	observer_test_checks(&s, &c)
	s.veto_at = last
	got, scratch_failure := callback.observe(callback.data, f.request)
	observer_test_refused(t, got, scratch_failure, {cleanup = .IO})
	testing.expect(t, s.locals == last - 1 && !c.stopped && s.latch == engine_ok() && memory.live == 0)

	// A stop at publication must merge any failed byte release.
	memory.fail_free_size = len(OBSERVER_TEST_BYTES)
	observer_test_checks(&s, &c)
	s.veto_at = last
	veto_failure: Held_Tree_Failure
	got, veto_failure = callback.observe(callback.data, f.request)
	observer_test_refused(t, got, veto_failure, {primary = .Invalid, cleanup = .IO})
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Timeout, .IO})
	testing.expect(t, s.locals == last && c.stopped && memory.live == 0)

	// A previous borrow's failed release comes before any next validation.
	observer_test_checks(&s, &c)
	_, failure = callback.observe(callback.data, f.request)
	if !testing.expect_value(t, failure, Held_Tree_Failure{}) do return
	last = s.locals
	got, failure = callback.observe(callback.data, {})
	observer_test_refused(t, got, failure, {cleanup = .IO})
	testing.expect(t, s.locals == last && memory.live == 0 && !c.stopped)

	_, failure = callback.observe(callback.data, f.request)
	if !testing.expect_value(t, failure, Held_Tree_Failure{}) do return
	last = s.locals
	_ = read_stop(&c, {.Unknown, .Authority, .Metadata})
	failure = read_observer_release(&working, {primary = .Invalid, cleanup = .Metadata})
	testing.expect_value(t, failure, Held_Tree_Failure{primary = .Invalid, cleanup = .Metadata})
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .Metadata})
	testing.expect(t, s.locals == last && memory.live == 0)
}
