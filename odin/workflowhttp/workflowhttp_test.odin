#+test
#+build darwin
package workflowhttp

// The command with a fake host, and the broker and node binding against the
// production admission of odin/flowrun. Only the key and revocation cases use
// descriptors, private pipes of the test. No file, signal, network or real
// credential is touched.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "../flowusage"
import fr "../flowrun"
import hg "../httpgrant"
import "../httpturns"

@(private = "file")
BASE :: "https://api.openai.com/v1"

@(private = "file")
ONE :: `{"format":"noko-local-v1","id":"t","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"work","nodeId":"ag"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
TWICE :: `{"format":"noko-local-v1","id":"t","entryStepId":"seed","nodes":[{"id":"lit","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"seed","nodeId":"lit"},{"id":"w1","nodeId":"ag"},{"id":"w2","nodeId":"ag"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"w1"}},{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]}`

@(private = "file")
PLAIN :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
SANDBOXED :: `{"format":"noko-local-v1","id":"t","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"a","kind":"agent","agentSandbox":"read-only"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}}]}`

// The accepted tail, as separate tokens.
@(private = "file")
GOOD := [?]string {
	"--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m-1", "--grant-model", "m-1",
	"--endpoint", BASE, "--grant-endpoint", BASE, "--credential-fd", "3", "flow.json",
}

@(private = "file")
good_tail :: proc(extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..GOOD[:len(GOOD) - 1])
	append(&out, ..extra)
	append(&out, GOOD[len(GOOD) - 1])
	return out[:]
}

// --- claims and decide ----------------------------------------------------------

@(test)
only_an_http_option_name_claims_the_tail :: proc(t: ^testing.T) {
	testing.expect(t, claims({"--http", "openai", "f"}))
	testing.expect(t, claims({"--authorize-launch", "--usage", "--http", "openai", "f"}))
	testing.expect(t, claims({"--model", "m", "--http", "openai", "f"}))
	testing.expect(t, claims({"--http", "--help"}))
	testing.expect(t, !claims({}))
	testing.expect(t, !claims({"--store", "s", "--http", "openai"}))
	testing.expect(t, !claims({"--http-node", "n", "--http", "openai"}))
	testing.expect(t, !claims({"flow.json", "--http"}))
	testing.expect(t, !claims({"--model", "--http"}))
}

@(test)
the_grammar_takes_each_option_once_and_the_file_last :: proc(t: ^testing.T) {
	req, ok := decide(good_tail())
	testing.expect(t, ok)
	testing.expect_value(t, req.credential_fd, i32(3))
	testing.expect_value(t, req.revoke_fd, i32(-1))
	testing.expect_value(t, req.max_steps, u32(fr.MAX_BUDGET))
	testing.expect_value(t, req.deadline_ms, u64(fr.DEFAULT_DEADLINE_MS))
	testing.expect_value(t, req.path, "flow.json")
	testing.expect(t, !req.usage)
	full, fok := decide(good_tail("--revoke-fd", "65535", "--max-steps", "1", "--deadline-ms", "86399000", "--usage"))
	testing.expect(t, fok)
	testing.expect_value(t, full.revoke_fd, i32(65535))
	testing.expect_value(t, full.max_steps, u32(1))
	testing.expect_value(t, full.deadline_ms, u64(86_399_000))
	testing.expect(t, full.usage)
	help, hok := decide({"--http", "--help"})
	testing.expect(t, hok && help.help)

	bad_extras := [][]string {
		{"--model", "m-1"}, {"--broker-fd", "4"}, {"--nope"}, {"--revoke-fd", "2"}, {"--revoke-fd", "65536"},
		{"--revoke-fd", "3"}, {"--max-steps", "0"}, {"--max-steps", "257"}, {"--deadline-ms", "0"},
		{"--deadline-ms", "86399001"}, {"--deadline-ms", "007"},
	}
	for extra in bad_extras {
		_, bad := decide(good_tail(..extra))
		testing.expectf(t, !bad, "%v was accepted", extra)
	}
	// Each required option is missing once: the option and its value are removed.
	for i := 0; i < len(GOOD) - 1; i += 1 {
		if !strings.has_prefix(GOOD[i], "--") {
			continue
		}
		width := 1 if GOOD[i] == "--authorize-launch" else 2
		rest := make([dynamic]string, context.temp_allocator)
		append(&rest, ..GOOD[:i])
		append(&rest, ..GOOD[i + width:])
		_, bad := decide(rest[:])
		testing.expectf(t, !bad, "without %s was accepted", GOOD[i])
	}
	moved := make([dynamic]string, context.temp_allocator)
	append(&moved, "flow.json")
	append(&moved, ..GOOD[:len(GOOD) - 1])
	_, bad := decide(moved[:])
	testing.expect(t, !bad)
	dash := good_tail()
	dash[len(dash) - 1] = "-f"
	_, bad = decide(dash)
	testing.expect(t, !bad)
}

// --- execute --------------------------------------------------------------------

@(private = "file")
Fake :: struct {
	plan:        string,
	verdict:     httpturns.Verdict,
	use_real_check: bool,
	arms, secrets, runs: int,
	retention_joins: int,
	retention_status: fr.Status,
	offers:      int, // of the last bound run
	offers_ok:   bool,
	ids:         [256]u8, // its offered node ids, each followed by a comma
	ids_n:       int,
	secret_ok:   bool,
	stopped:     bool,
	now:         u64,
	now_after:   u64, // the clock after the key was read, when not zero
	fail_usage_write: bool,
	out, err:    [2048]u8,
	out_n, err_n: int,
	order:       [8]u8, // 'E' or 'O', one per write
	writes:      int,
	seen_key:    [32]u8,
	seen_key_n:  int,
}

@(private = "file")
h_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	f := (^Fake)(ctx)
	backing := make([]u8, len(f.plan), a)
	copy(backing, f.plan)
	return {status = .Ok, bytes = backing, backing = backing}
}

@(private = "file")
h_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	f := (^Fake)(ctx)
	if f.fail_usage_write && stream == .Err && strings.has_prefix(data, flowusage.PREFIX) {
		return false
	}
	if f.writes < len(f.order) {
		f.order[f.writes] = 'O' if stream == .Out else 'E'
	}
	f.writes += 1
	if stream == .Out {
		f.out_n += copy(f.out[f.out_n:], data)
	} else {
		f.err_n += copy(f.err[f.err_n:], data)
	}
	return true
}

@(private = "file")
h_check :: proc(ctx: rawptr, req: Request) -> httpturns.Verdict {
	f := (^Fake)(ctx)
	if f.use_real_check {
		return host_check(ctx, req)
	}
	return f.verdict
}

@(private = "file")
h_fd_open :: proc(ctx: rawptr, fd: i32) -> bool {
	return true
}

@(private = "file")
h_arm :: proc(ctx: rawptr) -> bool {
	(^Fake)(ctx).arms += 1
	return true
}

@(private = "file")
h_disarm :: proc(ctx: rawptr) {
}

@(private = "file")
h_secret :: proc(ctx: rawptr, fd: i32, buf: []u8, deadline_ms: u64) -> (int, bool) {
	f := (^Fake)(ctx)
	f.secrets += 1
	if f.now_after != 0 {
		f.now = f.now_after
	}
	if !f.secret_ok {
		return 0, false
	}
	return copy(buf, "sk-workflow"), true
}

@(private = "file")
h_stopped :: proc(ctx: rawptr) -> bool {
	return (^Fake)(ctx).stopped
}

@(private = "file")
h_now :: proc(ctx: rawptr) -> u64 {
	return (^Fake)(ctx).now
}

@(private = "file")
h_run :: proc(ctx: rawptr, plan: ^fr.Plan, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result {
	f := (^Fake)(ctx)
	f.runs += 1
	f.seen_key_n = copy(f.seen_key[:], credential)
	output := make([]u8, 6, a)
	copy(output, "ANSWER")
	return {code = .None, output = output, len = 6, a = a}
}

// The private callback: records the offers while the plan they borrow is alive,
// then answers as h_run does.
@(private = "file")
h_run_bound :: proc(ctx: rawptr, plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result {
	f := (^Fake)(ctx)
	f.offers = bound.n
	f.offers_ok = true
	for i in 0 ..< bound.n {
		o := bound.offers[i]
		f.offers_ok &&= o.node_id == bound.turns[i].node_id && o.handle == handle_of(i)
		f.ids_n += copy(f.ids[f.ids_n:], o.node_id)
		f.ids_n += copy(f.ids[f.ids_n:], ",")
	}
	return h_run(ctx, plan, cfg, g, credential, revoke_fd, a)
}

@(private = "file")
fake_new :: proc(plan: string) -> Fake {
	return Fake{plan = plan, verdict = .Ok, secret_ok = true, now = 1000}
}

@(private = "file")
run_cmd :: proc(f: ^Fake, tail: []string) -> int {
	h := Host{f, h_snapshot, h_write, h_check, h_fd_open, h_arm, h_disarm, h_secret, h_stopped, h_now, h_run}
	return execute(tail, h, context.allocator)
}

// run_cmd through the path process_main takes, with the bound-aware callback.
@(private = "file")
run_bound_cmd :: proc(f: ^Fake, tail: []string) -> int {
	h := Host{f, h_snapshot, h_write, h_check, h_fd_open, h_arm, h_disarm, h_secret, h_stopped, h_now, h_run}
	return execute_with(tail, h, h_run_bound, context.allocator)
}

@(test)
nothing_is_read_from_the_key_pipe_before_the_plan_and_binding_pass :: proc(t: ^testing.T) {
	Row :: struct {
		plan:    string,
		verdict: httpturns.Verdict,
		code:    int,
	}
	rows := []Row {
		{"{", .Ok, 1}, {PLAIN, .Ok, 1}, {SANDBOXED, .Ok, 1}, {ONE, .Public_Unavailable, 1},
		{ONE, .Model_Mismatch, 2}, {ONE, .Endpoint_Invalid, 2},
	}
	for row in rows {
		f := fake_new(row.plan)
		f.verdict = row.verdict
		code := run_cmd(&f, good_tail())
		testing.expectf(t, code == row.code, "%s %v: exit %d", row.plan, row.verdict, code)
		testing.expect_value(t, f.secrets, 0)
		testing.expect_value(t, f.runs, 0)
		testing.expect_value(t, f.out_n, 0)
	}
	// The sandbox refusal names the node.
	f := fake_new(SANDBOXED)
	_ = run_cmd(&f, good_tail())
	testing.expect(t, strings.contains(string(f.err[:f.err_n]), "access_unsupported node=a"))
	too_many_nodes_leave_the_key_alone(t)
}

// The node bound is decided before the signals are armed and the key is read.
@(private = "file")
too_many_nodes_leave_the_key_alone :: proc(t: ^testing.T) {
	f := fake_new(chain(17))
	testing.expect_value(t, run_cmd(&f, good_tail()), fr.exit_code(.Limit))
	testing.expect(t, strings.contains(string(f.err[:f.err_n]), fr.code_text(.Limit)))
	testing.expect_value(t, f.arms, 0)
	testing.expect_value(t, f.secrets, 0)
	testing.expect_value(t, f.runs, 0)
	testing.expect_value(t, f.out_n, 0)

	// A public caller's callback still runs for an admitted plan.
	public := fake_new(chain(16))
	testing.expect_value(t, run_cmd(&public, good_tail()), 0)
	testing.expect_value(t, public.runs, 1)
	testing.expect_value(t, string(public.seen_key[:public.seen_key_n]), "sk-workflow")

	// 16 distinct nodes and 17 uses of one node are inside the bound.
	sixteen := "a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15,a16,"
	for row in ([]struct {plan: string, offers: int, ids: string}{{chain(16), 16, sixteen}, {reused(17), 1, "ag,"}}) {
		g := fake_new(row.plan)
		testing.expect_value(t, run_bound_cmd(&g, good_tail()), 0)
		testing.expect_value(t, g.arms, 1)
		testing.expect_value(t, g.secrets, 1)
		testing.expect_value(t, g.runs, 1)
		testing.expect_value(t, g.offers, row.offers)
		testing.expect_value(t, string(g.ids[:g.ids_n]), row.ids)
		testing.expect(t, g.offers_ok)
	}
}

@(test)
the_real_binding_check_refuses_without_a_transport :: proc(t: ^testing.T) {
	f := fake_new(ONE)
	f.use_real_check = true
	testing.expect_value(t, run_cmd(&f, good_tail()), 1)
	testing.expect_value(t, f.secrets, 0)
	// A grant for another model is a usage error even without a transport.
	other := good_tail()
	other[8] = "m-2" // the value of --grant-model
	g := fake_new(ONE)
	g.use_real_check = true
	testing.expect_value(t, run_cmd(&g, other), 2)
	testing.expect_value(t, g.secrets, 0)
}

@(test)
an_unusable_key_never_runs :: proc(t: ^testing.T) {
	Row :: struct {
		stopped:   bool,
		now_after: u64,
		code:      int,
	}
	for row in ([]Row{{false, 0, 2}, {true, 0, 130}, {false, 301_000, 124}}) {
		f := fake_new(ONE)
		f.secret_ok = false
		f.stopped, f.now_after = row.stopped, row.now_after
		testing.expect_value(t, run_cmd(&f, good_tail()), row.code)
		testing.expect_value(t, f.runs, 0)
		testing.expect_value(t, f.out_n, 0)
	}
	// A good key that used up the whole deadline is a timeout too.
	f := fake_new(ONE)
	f.now_after = 301_000
	testing.expect_value(t, run_cmd(&f, good_tail()), 124)
	testing.expect_value(t, f.runs, 0)
}

// --- the production key read with its revocation pipe ---------------------------

// Native is first, so the production secret, stop and clock procedures read
// this context as theirs. The fake procedures take the second field.
@(private = "file")
Keyed :: struct {
	native:        Native,
	fake:          Fake,
	revoke_after:  posix.FD, // written once the key was read, negative for never
	returned:      bool, // the key read came back
	wiped:         bool, // and left nothing in the buffer after a failure
	drained:       u32, // atomic: the revoker saw the partial key taken
}

@(private = "file")
keyed_secret :: proc(ctx: rawptr, fd: i32, buf: []u8, deadline_ms: u64) -> (n: int, ok: bool) {
	k := (^Keyed)(ctx)
	n, ok = host_secret(ctx, fd, buf, deadline_ms)
	k.returned = true
	k.wiped = n == 0
	for b in buf {
		k.wiped &&= b == 0
	}
	if k.revoke_after >= 0 {
		byte := [1]u8{'x'}
		posix.write(k.revoke_after, raw_data(byte[:]), 1)
	}
	return
}

@(private = "file")
keyed_host :: proc(k: ^Keyed) -> Host {
	h := native_host(&k.native)
	h.ctx = k
	h.snapshot = proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot { return h_snapshot(&(^Keyed)(ctx).fake, path, a) }
	h.write = proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool { return h_write(&(^Keyed)(ctx).fake, stream, data) }
	h.check = proc(ctx: rawptr, req: Request) -> httpturns.Verdict { return .Ok }
	h.arm = proc(ctx: rawptr) -> bool { return true }
	h.disarm = proc(ctx: rawptr) {}
	h.secret = keyed_secret
	return h
}

@(private = "file")
keyed_run :: proc(ctx: rawptr, plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result {
	return h_run_bound(&(^Keyed)(ctx).fake, plan, bound, cfg, g, credential, revoke_fd, a)
}

@(private = "file")
Revoking :: enum u8 {
	Byte,       // data on the revocation pipe while the key writer is idle
	Closed,     // its writer closed instead
	After_Key,  // revoked once the whole key was read
	Never_Sent, // no revocation: the idle writer runs into the deadline
	Valid,      // the whole key and its end, the revocation pipe quiet
	No_Pipe,    // the same without a revocation descriptor
}

// Revokes only after the reader has drained the partial key, so the stop meets a
// buffer that holds secret bytes. lifetime: k is the caller's, joined before it ends.
@(private = "file")
revoker :: proc(k: ^Keyed, key_rd, revoke_wr: posix.FD, by_close: bool) {
	for _ in 0 ..< 3000 {
		p := posix.pollfd{fd = key_rd, events = {.IN}}
		if posix.poll(&p, 1, 0) == 0 {
			sync.atomic_store(&k.drained, 1)
			break
		}
		time.sleep(time.Millisecond)
	}
	if by_close {
		posix.close(revoke_wr)
	} else {
		byte := [1]u8{'x'}
		posix.write(revoke_wr, raw_data(byte[:]), 1)
	}
}

@(private = "file")
open_fd :: proc(fd: posix.FD) -> bool { return posix.fcntl(fd, .GETFD) >= 0 }

// The pipe ends sit at or above this number, so nothing else takes one that was freed.
@(private = "file")
HIGH_FD :: 100

@(private = "file")
End :: enum u8 {Key_Read, Key_Write, Revoke_Read, Revoke_Write}

// Who closes what in one case. An end is either still the fixture's (held) or
// was handed to exactly one other owner, the native one or the revoker.
@(private = "file")
Ends :: struct {
	at:       [End]posix.FD, // the number each end was acquired at, zero for never
	held:     [End]bool,
	handed:   [End]bool,
	closes:   [End]int, // closes the fixture made
	kept:     [End]posix.FD, // put on a number the native owner released, zero for none
	joins:    int,
	executed: bool,
}

@(private = "file")
Fault :: enum u8 {
	None,
	Second_Pipe,   // the revocation pipe cannot be made
	Partial_Claim, // the native owner takes the key reader only
	Refused_Start, // no revoker thread after both claims
}

@(private = "file")
pipe_acquire :: proc(e: ^Ends, rd, wr: End) -> bool {
	p: [2]posix.FD
	if posix.pipe(&p) != .OK { return false }
	for end, i in ([2]End{rd, wr}) {
		high := posix.FD(posix.fcntl(p[i], .DUPFD_CLOEXEC, c.int(HIGH_FD)))
		posix.close(p[i])
		if high >= 0 { e.at[end], e.held[end] = high, true }
	}
	return e.held[rd] && e.held[wr]
}

@(private = "file")
end_close :: proc(e: ^Ends, end: End) {
	if !e.held[end] { return }
	e.held[end] = false
	e.closes[end] += 1
	posix.close(e.at[end])
}

@(private = "file")
end_hand :: proc(e: ^Ends, end: End) {
	if !e.held[end] { return }
	e.held[end], e.handed[end] = false, true
}

@(private = "file")
ends_close :: proc(e: ^Ends) {
	for end in End { end_close(e, end) }
}

@(private = "file")
Starter :: #type proc(k: ^Keyed, key_rd, revoke_wr: posix.FD, by_close: bool) -> ^thread.Thread

@(private = "file")
start_revoker :: proc(k: ^Keyed, key_rd, revoke_wr: posix.FD, by_close: bool) -> ^thread.Thread {
	// lifetime: k lives on the caller's frame, which joins the thread before it ends.
	return thread.create_and_start_with_poly_data4(k, key_rd, revoke_wr, by_close, revoker)
}

@(private = "file")
refuse_start :: proc(k: ^Keyed, key_rd, revoke_wr: posix.FD, by_close: bool) -> ^thread.Thread { return nil }

// e is the caller's, so the ledger can be read after every defer here has run.
@(private = "file")
revocation_case :: proc(t: ^testing.T, how: Revoking, e: ^Ends, fault: Fault = .None) {
	defer ends_close(e)
	if !testing.expect(t, pipe_acquire(e, .Key_Read, .Key_Write)) { return }
	if fault == .Second_Pipe { return }
	if !testing.expect(t, pipe_acquire(e, .Revoke_Read, .Revoke_Write)) { return }
	key_rd, key_wr := e.at[.Key_Read], e.at[.Key_Write]
	revoke_rd, revoke_wr := e.at[.Revoke_Read], e.at[.Revoke_Write]

	complete := how == .After_Key || how == .Valid || how == .No_Pipe
	text := "sk-workflow" if complete else "sk-part"
	if !testing.expect_value(t, int(posix.write(key_wr, raw_data(text), uint(len(text)))), len(text)) { return }
	if complete { end_close(e, .Key_Write) }

	deadline_ms := 400 if how == .Never_Sent else 20_000
	// A number far above the descriptor limit is never open.
	named := posix.FD(65535) if fault == .Partial_Claim else revoke_rd
	key_text, deadline_text, revoke_text: [24]u8
	args: [len(GOOD) + 4]string
	n := copy(args[:], GOOD[:len(GOOD) - 2])
	args[n] = fmt.bprintf(key_text[:], "%d", i32(key_rd))
	args[n + 1] = "--deadline-ms"
	args[n + 2] = fmt.bprintf(deadline_text[:], "%d", deadline_ms)
	n += 3
	if how != .No_Pipe {
		args[n] = "--revoke-fd"
		args[n + 1] = fmt.bprintf(revoke_text[:], "%d", i32(named))
		n += 2
	}
	args[n] = GOOD[len(GOOD) - 1]
	tail := args[:n + 1]
	req, valid := decide(tail)
	if !testing.expect(t, valid && req.credential_fd == i32(key_rd) && req.revoke_fd == (-1 if how == .No_Pipe else i32(named))) { return }

	k := Keyed{native = native_claim(tail), fake = fake_new(ONE), revoke_after = -1}
	// Each transfer counts by itself, so a partial claim leaves no end with two owners.
	if k.native.credential == i32(key_rd) { end_hand(e, .Key_Read) }
	if k.native.revoke.fd == c.int(revoke_rd) { end_hand(e, .Revoke_Read) }
	// The handed readers are released only by their owner, on every path.
	defer native_release(&k.native)
	claimed := e.handed[.Key_Read] && e.handed[.Revoke_Read] == (how != .No_Pipe)
	if !claimed {
		testing.expect(t, fault == .Partial_Claim, "the native owner did not take its descriptors")
		return
	}
	if how == .After_Key { k.revoke_after = revoke_wr }

	th: ^thread.Thread
	if how == .Byte || how == .Closed {
		start := refuse_start if fault == .Refused_Start else start_revoker
		th = start(&k, key_rd, revoke_wr, how == .Closed)
		if th == nil {
			testing.expect(t, fault == .Refused_Start, "no revoker thread")
			native_release(&k.native)
			// Whoever takes the two numbers next keeps them through the cleanup of this case.
			for end in ([?]End{.Key_Read, .Revoke_Read}) {
				e.kept[end] = posix.FD(posix.fcntl(0, .DUPFD_CLOEXEC, c.int(e.at[end])))
			}
			return
		}
		if how == .Closed { end_hand(e, .Revoke_Write) } // the revoker closes it
	}

	start := time.tick_now()
	e.executed = true
	code := execute_with(tail, keyed_host(&k), keyed_run, context.allocator)
	spent := time.tick_since(start)
	if th != nil {
		thread.join(th)
		thread.destroy(th)
		e.joins += 1
		testing.expect(t, sync.atomic_load(&k.drained) == 1, "the revocation did not meet a partial key")
	}

	testing.expect(t, k.returned)
	testing.expect(t, !open_fd(key_rd), "the key descriptor stayed open")
	if how != .No_Pipe { testing.expect(t, open_fd(revoke_rd)) } // owned until the release
	native_release(&k.native)
	if how != .No_Pipe { testing.expect(t, !open_fd(revoke_rd), "the revocation descriptor stayed open") }

	switch how {
	case .Byte, .Closed:
		testing.expect_value(t, code, 130)
		testing.expect(t, spent < 10 * time.Second, "cancellation waited for the deadline")
		testing.expect(t, k.wiped)
		testing.expect_value(t, k.fake.runs, 0)
	case .After_Key:
		testing.expect_value(t, code, 130)
		testing.expect_value(t, k.fake.runs, 0)
	case .Never_Sent:
		testing.expect_value(t, code, 124)
		testing.expect(t, k.wiped)
		testing.expect_value(t, k.fake.runs, 0)
	case .Valid, .No_Pipe:
		testing.expect_value(t, code, 0)
		testing.expect_value(t, k.fake.runs, 1)
		testing.expect_value(t, string(k.fake.seen_key[:k.fake.seen_key_n]), "sk-workflow")
	}
}

// Every acquired end has one close: the fixture's own, or that of the one owner
// it was handed to. None stays open.
@(private = "file")
expect_one_close_each :: proc(t: ^testing.T, e: ^Ends, loc := #caller_location) {
	for end in End {
		if e.at[end] == 0 { continue }
		testing.expect(t, !e.held[end], "an end was not released", loc = loc)
		testing.expect_value(t, e.closes[end] + int(e.handed[end]), 1, loc = loc)
		if e.kept[end] == 0 { testing.expect(t, !open_fd(e.at[end]), "an end stayed open", loc = loc) }
	}
}

@(test)
a_revocation_ends_the_wait_for_the_key :: proc(t: ^testing.T) {
	for how in Revoking {
		e: Ends
		revocation_case(t, how, &e)
		expect_one_close_each(t, &e)
		testing.expect(t, e.executed)
		testing.expect_value(t, e.joins, 1 if how == .Byte || how == .Closed else 0)
	}
}

@(test)
a_refused_revoker_closes_each_pipe_end_once :: proc(t: ^testing.T) {
	for how in ([?]Revoking{.Byte, .Closed}) {
		e: Ends
		revocation_case(t, how, &e, .Refused_Start)
		expect_one_close_each(t, &e)
		testing.expect(t, !e.executed)
		testing.expect_value(t, e.joins, 0)
		testing.expect(t, e.handed[.Key_Read] && e.handed[.Revoke_Read] && !e.handed[.Revoke_Write])
		testing.expect_value(t, e.closes[.Revoke_Read], 0)
		testing.expect_value(t, e.closes[.Revoke_Write], 1)
		// A second close of a released reader would have taken its successor.
		for end in ([?]End{.Key_Read, .Revoke_Read}) {
			testing.expect_value(t, e.kept[end], e.at[end])
			testing.expect(t, open_fd(e.kept[end]), "a released number was closed again")
			if e.kept[end] > 0 { posix.close(e.kept[end]) }
		}
	}
}

@(test)
a_failed_setup_or_partial_claim_closes_each_pipe_end_once :: proc(t: ^testing.T) {
	short: Ends
	revocation_case(t, .Byte, &short, .Second_Pipe)
	expect_one_close_each(t, &short)
	testing.expect_value(t, short.closes[.Key_Read], 1)
	testing.expect_value(t, short.closes[.Key_Write], 1)
	testing.expect_value(t, short.at[.Revoke_Read], posix.FD(0))
	testing.expect(t, !short.executed)

	part: Ends
	revocation_case(t, .Byte, &part, .Partial_Claim)
	expect_one_close_each(t, &part)
	testing.expect(t, part.handed[.Key_Read] && !part.handed[.Revoke_Read])
	testing.expect_value(t, part.closes[.Revoke_Read], 1)
	testing.expect(t, !part.executed)
}

@(test)
the_usage_line_comes_before_the_answer :: proc(t: ^testing.T) {
	f := fake_new(ONE)
	testing.expect_value(t, run_cmd(&f, good_tail("--usage")), 0)
	testing.expect_value(t, string(f.seen_key[:f.seen_key_n]), "sk-workflow")
	testing.expect_value(t, string(f.out[:f.out_n]), "ANSWER\n")
	testing.expect(t, strings.has_prefix(string(f.err[:f.err_n]), flowusage.PREFIX))
	testing.expect_value(t, string(f.order[:f.writes]), "EOO")

	g := fake_new(ONE)
	g.fail_usage_write = true
	testing.expect_value(t, run_cmd(&g, good_tail("--usage")), 1)
	testing.expect_value(t, g.out_n, 0)
}

// --- nodes and broker -------------------------------------------------------------

@(private = "file")
compile :: proc(t: ^testing.T, json: string) -> ^fr.Plan {
	plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	return plan
}

// A literal step followed by n distinct agent steps.
@(private = "file")
chain :: proc(n: int) -> string {
	nodes := strings.builder_make(context.temp_allocator)
	steps := strings.builder_make(context.temp_allocator)
	moves := strings.builder_make(context.temp_allocator)
	strings.write_string(&nodes, `{"id":"lit","kind":"literal","text":"go"}`)
	strings.write_string(&steps, `{"id":"s0","nodeId":"lit"}`)
	for i in 1 ..= n {
		fmt.sbprintf(&nodes, `,{{"id":"a%d","kind":"agent"}}`, i)
		fmt.sbprintf(&steps, `,{{"id":"s%d","nodeId":"a%d"}}`, i, i)
		fmt.sbprintf(&moves, `%s{{"fromStepId":"s%d","target":{{"kind":"local","toStepId":"s%d"}}}}`, "," if i > 1 else "", i - 1, i)
	}
	return fmt.tprintf(`{{"format":"noko-local-v1","id":"t","entryStepId":"s0","nodes":[%s],"steps":[%s],"transitions":[%s]}}`,
		strings.to_string(nodes), strings.to_string(steps), strings.to_string(moves))
}

// A literal step followed by n steps of one agent node.
@(private = "file")
reused :: proc(n: int) -> string {
	steps := strings.builder_make(context.temp_allocator)
	moves := strings.builder_make(context.temp_allocator)
	strings.write_string(&steps, `{"id":"s0","nodeId":"lit"}`)
	for i in 1 ..= n {
		fmt.sbprintf(&steps, `,{{"id":"s%d","nodeId":"ag"}}`, i)
		fmt.sbprintf(&moves, `%s{{"fromStepId":"s%d","target":{{"kind":"local","toStepId":"s%d"}}}}`, "," if i > 1 else "", i - 1, i)
	}
	return fmt.tprintf(`{{"format":"noko-local-v1","id":"t","entryStepId":"s0","nodes":[{{"id":"lit","kind":"literal","text":"go"}},{{"id":"ag","kind":"agent"}}],"steps":[%s],"transitions":[%s]}}`,
		strings.to_string(steps), strings.to_string(moves))
}

@(private = "file")
never :: proc(ctx: rawptr) -> bool {
	return false
}

@(test)
bound_nodes_pass_the_production_admission :: proc(t: ^testing.T) {
	g := Grant{"openai", "m-1", BASE}
	for row in ([]struct {json: string, nodes: int}{{ONE, 1}, {TWICE, 1}, {chain(16), 16}}) {
		plan := compile(t, row.json)
		defer fr.plan_release(&plan)
		turns: [fr.MAX_TURN_NODES]fr.Turn_Request
		offers: [fr.MAX_TURN_NODES]fr.Turn_Offer
		n, code := bind_nodes(plan, g, turns[:], offers[:])
		testing.expect_value(t, code, fr.Code.None)
		testing.expect_value(t, n, row.nodes)
		b := Broker{provider = g.provider, model = g.model, endpoint = g.endpoint, nodes = u64(n)}
		ctx := fr.Turn_Context {
			broker = hg.Broker{ctx = &b, issuer = ISSUER, lease = broker_lease, attest = broker_attest, redeem = broker_redeem},
			offers = offers[:n],
			revoke = httpturns.Revoke{revoked = never},
			plan = PLAN_ID, owner_epoch = OWNER_EPOCH, execution = EXECUTION_ID, clock_id = CLOCK_ID,
		}
		testing.expect(t, fr.turn_host_check(plan, turns[:n], ctx))
	}
	plan := compile(t, chain(17))
	defer fr.plan_release(&plan)
	turns: [fr.MAX_TURN_NODES]fr.Turn_Request
	offers: [fr.MAX_TURN_NODES]fr.Turn_Offer
	_, code := bind_nodes(plan, g, turns[:], offers[:])
	testing.expect_value(t, code, fr.Code.Limit)
}

@(private = "file")
Use_Log :: struct {
	count: int,
	key:   [32]u8,
	n:     int,
}

@(private = "file")
use_key :: proc(user: rawptr, credential: string) {
	l := (^Use_Log)(user)
	l.count += 1
	l.n = copy(l.key[:], credential)
}

@(test)
the_broker_attests_only_this_run :: proc(t: ^testing.T) {
	b := Broker{provider = "openai", model = "m-1", endpoint = BASE, credential = "sk-x", nodes = 2, end_ms = 5000}
	id := hg.Identity{run = RUN_ID, plan = PLAN_ID, owner_epoch = OWNER_EPOCH, execution = EXECUTION_ID, step = 9, node = 9, serial = 3}
	lease, ok := broker_attest(&b, handle_of(1), id)
	testing.expect(t, ok)
	testing.expect_value(t, lease.handle, hg.Handle{ISSUER, 2, 1})
	testing.expect(t, lease.identity == id)
	testing.expect_value(t, lease.provider, "openai")
	testing.expect_value(t, lease.end_ms, u64(5000))
	testing.expect_value(t, lease.clock_id, CLOCK_ID)

	for h in ([]hg.Handle{{ISSUER + 1, 1, 1}, {ISSUER, 0, 1}, {ISSUER, 3, 1}, {ISSUER, 1, 2}}) {
		_, refused := broker_attest(&b, h, id)
		testing.expectf(t, !refused, "%v was attested", h)
	}
	for k in 0 ..< 4 {
		other := id
		switch k {
		case 0: other.run += 1
		case 1: other.plan += 1
		case 2: other.owner_epoch += 1
		case 3: other.execution += 1
		}
		_, refused := broker_attest(&b, handle_of(0), other)
		testing.expectf(t, !refused, "field %d", k)
	}
	_, without_identity := broker_lease(&b, handle_of(0))
	testing.expect(t, !without_identity)
}

@(test)
the_broker_lends_the_key_at_most_sixty_four_times :: proc(t: ^testing.T) {
	b := Broker{credential = "sk-x", nodes = 1}
	log: Use_Log
	for i in 0 ..< 64 {
		testing.expectf(t, broker_redeem(&b, handle_of(0), use_key, &log), "redemption %d", i + 1)
	}
	testing.expect(t, !broker_redeem(&b, handle_of(0), use_key, &log))
	testing.expect_value(t, log.count, 64)
	testing.expect_value(t, string(log.key[:log.n]), "sk-x")
	empty := Broker{nodes = 1}
	testing.expect(t, !broker_redeem(&empty, handle_of(0), use_key, &log))
	testing.expect(t, !broker_redeem(&b, handle_of(1), use_key, &log))
}


@(private = "file")
retention_run_bound :: proc(ctx: rawptr, plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant,
                            credential: string, _revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result {
	f := (^Fake)(ctx)
	f.runs += 1
	scheduler := fr.Host {
		ctx = f,
		now_ms = h_now,
		cancelled = h_stopped,
		start = proc(ctx: rawptr, job: ^fr.Job) -> bool {
			fr.job_complete(job, (^Fake)(ctx).retention_status, transmute([]u8)string("joined"))
			return true
		},
		join = proc(ctx: rawptr, _job: ^fr.Job) {
			(^Fake)(ctx).retention_joins += 1
		},
	}
	return run_bound(plan, bound, cfg, scheduler, g, credential, {revoked = never}, a)
}

@(test)
http_cli_publishes_only_a_new_joined_terminal_result :: proc(t: ^testing.T) {
	for status in ([2]fr.Status{.Ok, .Failed}) {
		f := fake_new(ONE)
		f.retention_status = status
		h := Host{&f, h_snapshot, h_write, h_check, h_fd_open, h_arm, h_disarm, h_secret, h_stopped, h_now, h_run}
		completed := false
		code := execute_with(GOOD[:], h, retention_run_bound, context.allocator, &completed)
		testing.expect(t, completed)
		testing.expect_value(t, f.retention_joins, 1)
		testing.expect_value(t, code, 0 if status == .Ok else 1)
	}
	f := fake_new(ONE)
	f.stopped = true
	h := Host{&f, h_snapshot, h_write, h_check, h_fd_open, h_arm, h_disarm, h_secret, h_stopped, h_now, h_run}
	completed := false
	_ = execute_with(GOOD[:], h, retention_run_bound, context.allocator, &completed)
	testing.expect(t, !completed)
	testing.expect_value(t, f.runs, 0)
}
