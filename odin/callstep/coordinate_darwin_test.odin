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
	conversation: ^Conversation,
	run_id: u64,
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
	if c := f.conversation; c != nil {
		c.issued = {f.run_id,1,1}
		c.event.kind = .Claude_Success
		c.event.length = u16(copy(c.event.bytes[:],"private-session"))
	}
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

@(test)
conversation_confirmation_and_reservation_recheck :: proc(t: ^testing.T) {
	f := open_fixture(t,"conversations") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)

	// A legacy row retains its original binding and terminal seal after upgrade.
	legacy := request(f,1)
	ordinary := Fake{now=10}
	o,err := call(legacy,&ordinary)
	release_outcome(&o)
	if !testing.expect_value(t,err,Error.None) {return}
	source_req := request(f,2)
	source_req.binding.route = .Agent
	source: Conversation
	defer wipe_conversation(&source)
	scope,ok := make_conversation_scope(source_req.root,nil,"/exe","/work","/home","configured")
	if !testing.expect(t,ok) {return}
	source.scope = scope
	source_req.conversation = &source
	created := Fake{now=10,conversation=&source,run_id=2}
	o,err = call(source_req,&created)
	testing.expect(t,err == .None && o.execution == (Execution_ID{2,1,1}))
	release_outcome(&o)

	continued: Conversation
	defer wipe_conversation(&continued)
	continued.scope = scope
	continued_req := request(f,3)
	continued_req.binding.route = .Agent
	continued_req.binding.input[0] = 13
	id,valid := parse_conversation_ids("call-2-1-1","2")
	testing.expect(t,valid && id == (Execution_ID{2,1,1}))
	for bad in ([?]string{"call-02-1-1","call-2-01-1","call-2-1-0","call-2-128-1","call-2-1-257","2"}) {
		_, allowed := parse_conversation_ids(bad,"2")
		testing.expect(t,!allowed)
	}
	if !testing.expect_value(t,lookup_conversation(continued_req.root,id,continued_req.binding,&continued),Error.None) {return}
	continued_req.conversation = &continued

	// A source modified after preparation fails inside the reservation itself.
	db,db_err := open_store(continued_req.root,.Existing)
	if !testing.expect_value(t,db_err,Error.None) {return}
	testing.expect_value(t,sql_run(db,"UPDATE conversations SET confirmed=0 WHERE run_id=2"),Error.None)
	testing.expect_value(t,close_store(db),Error.None)
	bad := Fake{now=10,conversation=&continued,run_id=3}
	o,err = call(continued_req,&bad)
	testing.expect(t,err == .Refused && bad.starts == 0 && !o.receipted)
	release_outcome(&o)
	db,db_err = open_store(continued_req.root,.Existing)
	if !testing.expect_value(t,db_err,Error.None) {return}
	testing.expect_value(t,sql_run(db,"UPDATE conversations SET confirmed=1 WHERE run_id=2"),Error.None)
	count,count_err := sql_count(db,"SELECT count(*) FROM receipts WHERE run_id=3")
	testing.expect(t,count_err == .None && count == 0)
	testing.expect_value(t,close_store(db),Error.None)

	// A failed terminal commit or a failed readback never confirms a source.
	for failure,i in ([?]Fault{.Settle_Commit,.Close_Readback,.Reopen_Readback,.Damage_Readback}) {
		req := continued_req
		req.run_id = u64(i+10)
		req.fault = failure
		fake := Fake{now=10,conversation=&continued,run_id=req.run_id}
		o,err = call(req,&fake)
		testing.expect(t,err != .None && o.execution.run == 0 && !o.receipted)
		release_outcome(&o)
		testing.expect(t,lookup_conversation(req.root,{run=req.run_id},req.binding,&continued) != .None)
	}
}

@(test)
checked_head_is_held_through_issue_and_released_before_dispatch :: proc(t: ^testing.T) {
	f := open_fixture(t,"head-check") or_else {}
	if f.path == "" {return}
	defer close_fixture(f)
	State :: struct {checks, releases, starts: int, held, stale: bool}
	begin :: proc(ctx: rawptr) -> bool {
		state := (^State)(ctx)
		state.checks += 1
		if state.held || (state.stale && state.checks == 2) {return false}
		state.held = true
		return true
	}
	end :: proc(ctx: rawptr) -> bool {
		state := (^State)(ctx)
		if !state.held {return false}
		state.held = false
		state.releases += 1
		return true
	}
	execute :: proc(ctx: rawptr, _: u64, out: []u8) -> Executed {
		state := (^State)(ctx)
		state.starts += 1
		if state.held || state.releases != 2 {return {status=.Failed}}
		n := copy(out,"accepted")
		return {status=.Completed,issues=1,has_output=true,length=n}
	}
	state := State{stale=true}
	driver := Executor{ctx=&state,live=begin,release_live=end,run=execute,
		now_ms=proc(_: rawptr) -> u64 {return 10},cancelled=proc(_: rawptr) -> bool {return false}}
	o,err := coordinate(request(f,1),driver,context.allocator)
	release_outcome(&o)
	testing.expect(t,err == .Refused && state.checks == 2 && state.releases == 1 && state.starts == 0 && !state.held)
	testing.expect(t,!private_database(f.fd))
	state = {}
	o,err = coordinate(request(f,1),driver,context.allocator)
	defer release_outcome(&o)
	testing.expect(t,err == .None && o.status == .Completed && state.starts == 1 && !state.held)
}
