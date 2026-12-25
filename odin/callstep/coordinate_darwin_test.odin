#+test
#+build darwin
package callstep

// Native receipt checks over real private directories. The gate supplies a
// resolved, empty, private root in CALLSTEP_TEST_ROOT.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "decide"

TEST_ROOT :: #config(CALLSTEP_TEST_ROOT, "")

@(private = "file")
Fake :: struct {
	now, advance:           u64,
	cancel, cancel_on_run: bool,
	starts, joins:          int,
}

@(private = "file")
fake_now :: proc(ctx: rawptr) -> u64 {return (^Fake)(ctx).now}

@(private = "file")
fake_cancelled :: proc(ctx: rawptr) -> bool {return (^Fake)(ctx).cancel}

@(private = "file")
fake_run :: proc(ctx: rawptr, remaining: u64, out: []u8) -> Executed {
	f := (^Fake)(ctx)
	f.starts += 1
	f.now += f.advance
	if f.cancel_on_run {f.cancel = true}
	f.joins += 1
	n := copy(out, "accepted")
	// The late success must not replace a cancellation or expiry.
	return {status = .Completed, issues = 1, has_output = true, length = n}
}

@(private = "file")
Fixture :: struct {
	path: string,
	fd:   i32,
}

@(private = "file")
open_fixture :: proc(t: ^testing.T, name: string) -> (f: Fixture, ok: bool) {
	if !testing.expect(t, TEST_ROOT != "", "CALLSTEP_TEST_ROOT is required") {return}
	f.path = fmt.tprintf("%s/%s", TEST_ROOT, name)
	c := strings.clone_to_cstring(f.path, context.temp_allocator)
	if !testing.expect(t, posix.mkdir(c, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	f.fd = i32(posix.open(c, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	return f, testing.expect(t, f.fd >= 0)
}

@(private = "file")
close_fixture :: proc(f: Fixture) {posix.close(posix.FD(f.fd))}

@(private = "file")
request :: proc(f: Fixture, run_id: u64, fault: Fault = .None) -> Request {
	return {
		root = {fd = f.fd, path = f.path},
		run_id = run_id,
		binding = {workflow = "demo", sequence = 1, step = "b", ordinal = 1, node = "n", route = .Pass},
		facts = {
			run_right = true, admitted = true, live = true, source_match = true, route_approved = true,
			selected_unique = true, selected = 1, candidate = 1, max_steps = 3, host_max = 256, plan_max = 3,
			timeout_ms = 100,
		},
		started_ms = 10,
		fault = fault,
	}
}

@(private = "file")
call :: proc(req: Request, fake: ^Fake, a := context.allocator) -> (Outcome, Error) {
	return coordinate(req, {ctx = fake, now_ms = fake_now, cancelled = fake_cancelled, run = fake_run}, a)
}

@(test)
one_issue_then_every_reuse_is_refused :: proc(t: ^testing.T) {
	f := open_fixture(t, "reuse") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)
	fake := Fake{now = 10}
	o, e := call(request(f, 1), &fake)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, o.status, decide.Status.Completed)
	testing.expect_value(t, o.issues, u32(1))
	testing.expect_value(t, string(output_bytes(&o)), "accepted")
	release_outcome(&o)
	o, e = call(request(f, 1), &fake)
	testing.expect_value(t, e, Error.Reused)
	release_outcome(&o)
	changed := request(f, 1)
	changed.binding.route = .Agent
	o, e = call(changed, &fake)
	testing.expect_value(t, e, Error.Reused)
	release_outcome(&o)
	testing.expect_value(t, fake.starts, 1)
	testing.expect_value(t, fake.joins, 1)
}

@(test)
cancellation_and_deadline_win_over_success :: proc(t: ^testing.T) {
	f := open_fixture(t, "cancel") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)

	before := Fake{now = 10, cancel = true}
	o, e := call(request(f, 1), &before)
	testing.expect(t, e == .None && o.status == .Cancelled && !o.receipted && before.starts == 0)
	release_outcome(&o)
	expired := Fake{now = 110}
	o, e = call(request(f, 1), &expired)
	testing.expect(t, e == .None && o.status == .Timed_Out && !o.receipted && expired.starts == 0)
	release_outcome(&o)

	during := Fake{now = 10, cancel_on_run = true}
	o, e = call(request(f, 1), &during)
	testing.expect(t, e == .None && o.status == .Cancelled && o.receipted && !o.has_output && during.joins == 1)
	release_outcome(&o)
	late := Fake{now = 10, advance = 100}
	o, e = call(request(f, 2), &late)
	testing.expect(t, e == .None && o.status == .Timed_Out && o.receipted && !o.has_output && late.joins == 1)
	release_outcome(&o)
}

@(test)
failed_writes_and_damaged_readback_never_relaunch :: proc(t: ^testing.T) {
	f := open_fixture(t, "faults") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)
	cases := [?]struct {fault: Fault, want: Error, starts: int, reusable: bool} {
		{.Reserve_Commit, .Storage, 0, true},
		{.Issue_Commit, .Storage, 0, false},
		{.Settle_Commit, .Storage, 1, false},
		{.Damage_Readback, .Corrupt, 1, false},
	}
	for c, i in cases {
		fake := Fake{now = 10}
		o, e := call(request(f, u64(i + 1), c.fault), &fake)
		testing.expectf(t, e == c.want && !o.receipted && fake.starts == c.starts, "%v gave %v", c.fault, e)
		release_outcome(&o)
		o, e = call(request(f, u64(i + 1)), &fake)
		testing.expectf(t, e == (Error.None if c.reusable else Error.Reused), "%v retry gave %v", c.fault, e)
		testing.expect_value(t, fake.starts, c.starts + int(c.reusable))
		release_outcome(&o)
	}
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
allocation_failure_precedes_reservation :: proc(t: ^testing.T) {
	f := open_fixture(t, "memory") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)
	fake := Fake{now = 10}
	o, e := call(request(f, 1), &fake, mem.Allocator{procedure = refuse_allocation})
	testing.expect(t, e == .Out_Of_Memory && fake.starts == 0)
	release_outcome(&o)
	o, e = call(request(f, 1), &fake)
	testing.expect(t, e == .None && fake.starts == 1)
	release_outcome(&o)
}

@(test)
foreign_or_open_roots_are_refused :: proc(t: ^testing.T) {
	f := open_fixture(t, "roots") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)
	fake := Fake{now = 10}
	stray := posix.openat(posix.FD(f.fd), "session.db", {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	posix.close(stray)
	o, e := call(request(f, 1), &fake)
	testing.expect_value(t, e, Error.Unsafe_Root)
	release_outcome(&o)
	testing.expect(t, posix.unlinkat(posix.FD(f.fd), "session.db", {}) == .OK)
	testing.expect(t, posix.fchmod(posix.FD(f.fd), transmute(posix.mode_t)u16(0o755)) == .OK)
	o, e = call(request(f, 1), &fake)
	testing.expect_value(t, e, Error.Unsafe_Root)
	release_outcome(&o)
	testing.expect_value(t, fake.starts, 0)
}
