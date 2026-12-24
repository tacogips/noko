#+build darwin
#+test
package runhost

// Native lifecycle tests of the durable window host. They run the real execute
// entry over a private store under .raven with the real journal, driver and
// effect pool. The only agent is an offline script in a private directory. No
// network, provider or live data. The exact CLI invocation belongs to the
// separate process tests.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
WH_A :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},`
@(private = "file")
WH_B :: `,{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[`
@(private = "file")
WH_LEGACY :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
@(private = "file")
WH_SCRIPT :: `#!/bin/sh
/bin/cat >/dev/null
printf 'x\n' >> "$HOME/starts"
printf '%s\n' '{"type":"system","subtype":"init","session_id":"sess-1","model":"claude-test-1","permissionMode":"bypassPermissions"}'
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"ok","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":200000}},"stop_reason":"end_turn"}'
`

@(private = "file")
Wh_Ctx :: struct {
	source: string,
	cancel: bool,
	snaps:  int,
	// One transient boot identity loss, consumed by the next clock sample.
	boot_glitch: bool,
}

@(private = "file")
wh_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	c := (^Wh_Ctx)(ctx)
	if c.boot_glitch {
		c.boot_glitch = false
		return {}, false
	}
	return fake_boot(nil)
}

@(private = "file")
wh_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	c := (^Wh_Ctx)(ctx)
	c.snaps += 1
	buf, err := make([]u8, len(c.source), a)
	if err != nil {
		return {status = .Out_Of_Memory}
	}
	copy(buf, c.source)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
wh_signalled :: proc(ctx: rawptr) -> bool {
	return (^Wh_Ctx)(ctx).cancel
}

@(private = "file")
wh_platform :: proc(c: ^Wh_Ctx) -> Platform {
	return {
		ctx = c, snapshot = wh_snapshot, arm = fake_arm, disarm = fake_disarm, signalled = wh_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = wh_boot,
	}
}

@(private = "file")
wh_doc :: proc(worker, items: string, c: int) -> string {
	cc := "1" if c == 1 else "2"
	s, _ := strings.concatenate([]string{WH_A, worker, WH_B, items, `],"concurrency":`, cc, `,"window":true}}}]}`})
	return s
}

@(private = "file")
Wh_Fix :: struct {
	tmpl:  [posix.PATH_MAX + 1]u8,
	btmpl: [posix.PATH_MAX + 1]u8,
	root:  string,
	bin:   string,
	exe:   string,
	grant: fr.Grant,
	ctx:   Wh_Ctx,
}

@(private = "file")
wh_make :: proc(t: ^testing.T, fx: ^Wh_Fix, doc: string) -> bool {
	fx.ctx.source = doc
	fx.root = fixture_store(t, &fx.tmpl, "/rh-wh-XXXXXX")
	// Every fixture carries a real, valid grant over an offline worker, so
	// pure plan denials test the window rules and never a malformed grant.
	fx.bin = fixture_store(t, &fx.btmpl, "/rh-wh-bin-XXXXXX")
	fx.exe, _ = strings.concatenate([]string{fx.bin, "/worker"})
	if !testing.expect(t, os.write_entire_file_from_string(fx.exe, WH_SCRIPT, {.Read_User, .Write_User, .Execute_User}) == nil) {
		return false
	}
	fx.grant = fr.Grant{executable = fx.exe, working_dir = fx.bin, home = fx.bin}
	return true
}

@(private = "file")
wh_free :: proc(fx: ^Wh_Fix) {
	delete(fx.exe)
	delete(fx.ctx.source)
}

@(private = "file")
wh_request :: proc(fx: ^Wh_Fix, op: Operation, window: bool, grant: bool, id: u64 = 7) -> Request {
	req := Request {
		op = op, verb = operation_name(op), root = fx.root, run_id = id,
		max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS, durable_window = window,
	}
	if op == .Run {
		req.file = "/tmp/f.json"
	}
	if grant {
		req.has_grant, req.grant = true, fx.grant
	}
	return req
}

@(private = "file")
wh_run :: proc(fx: ^Wh_Fix, req: Request) -> (out: Report, code: int) {
	code = execute(req, wh_platform(&fx.ctx), context.allocator, &out)
	return out, code
}

@(private = "file")
WH_CANCELLED :: rs.Cause.Cancelled

@(private = "file")
wh_starts :: proc(fx: ^Wh_Fix) -> int {
	path, _ := strings.concatenate([]string{fx.bin, "/starts"})
	defer delete(path)
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		return 0
	}
	defer delete(data)
	n := 0
	for b in data {
		if b == '\n' {
			n += 1
		}
	}
	return n
}

@(private = "file")
wh_succeeded :: proc(out: Report) -> bool {
	return out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded
}

// A staged, nonterminal run built with the real journal over the fixture store.
// Closing it leaves the owner fence as a crashed holder would, so the next real
// execute is a takeover. The stage uses the same constant clock as the platform.
@(private = "file")
Wh_Stage :: struct {
	s:   ^Session,
	j:   Window_Journal,
	pin: Window_Pin,
	out: Report,
}

@(private = "file")
WH_STAGE_MS :: u64(1000)

@(private = "file")
wh_stage_close :: proc(g: ^Wh_Stage) {
	window_journal_release(&g.j)
	if g.s != nil {
		cleanup_session(g.s)
		g.s = nil
	}
	window_pin_release(&g.pin)
}

@(private = "file")
wh_stage_open :: proc(t: ^testing.T, fx: ^Wh_Fix, g: ^Wh_Stage) -> bool {
	src := transmute([]u8)fx.ctx.source
	pin, pcode := window_pin_open(src, true, context.allocator)
	if !testing.expect_value(t, pcode, fr.Code.None) {return false}
	g.pin = pin
	s, err := new(Session)
	if err != nil {return false}
	g.s = s
	req := wh_request(fx, .Run, true, true)
	s.a = context.allocator
	s.platform = Platform{now_ms = fake_now, boot_uuid = fake_boot, signalled = fake_signalled, wait_ms = fake_wait}
	s.req = req
	s.has_grant, s.grant = true, fx.grant
	s.out = &g.out
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.boot = arr16(1)
	s.result_ctx.host_fd = -1
	s.ws_a, _ = new(rs.Workspace)
	s.ws_b, _ = new(rs.Workspace)
	s.input_copy, _ = make([]u8, fr.MAX_JOINED_BYTES)
	if s.ws_a == nil || s.ws_b == nil || s.input_copy == nil {return false}
	root_fd, device, inode, wreason := walk_root(fx.root)
	if !testing.expect_value(t, wreason, st.Reason.None) {return false}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	if ist := acquire_owner(s); !testing.expect_value(t, ist.reason, st.Reason.None) {return false}
	hname := wh_host_name(req.run_id)
	hreason: st.Reason
	s.host_fd, hreason = make_host_dir(s.root_fd, string(hname[:]))
	if !testing.expect_value(t, hreason, st.Reason.None) {return false}
	seal, sealed := window_seal(&g.pin, src, req, s.boot, WH_STAGE_MS)
	if !testing.expect(t, sealed) {return false}
	s.header, s.identity, s.binding_bytes, s.binding_fp = seal.header, seal.header.identity, seal.binding, seal.grant_fp
	if !testing.expect_value(t, write_immutable(s.host_fd, "source", src, device), st.Reason.None) {return false}
	if !testing.expect_value(t, write_immutable(s.host_fd, "binding", seal.binding[:], device), st.Reason.None) {return false}
	s.result_ctx = {host_fd = s.host_fd, device = device, identity = s.identity}
	view, vok := local.window_owner_view(&g.pin.owner)
	if !testing.expect(t, vok) {return false}
	if !testing.expect(t, window_journal_init(&g.j, s, view, context.allocator)) {return false}
	return testing.expect(t, window_journal_create(&g.j))
}

@(private = "file")
wh_host_name :: proc(run_id: u64) -> [18]u8 {
	idname := id_hex(run_id)
	hname: [18]u8
	copy(hname[:2], "h-")
	copy(hname[2:], idname[:])
	return hname
}

@(private = "file")
wh_stage_adv :: proc(g: ^Wh_Stage, cmd: rs.Command) -> Adv {
	return window_journal_advance(&g.j, rs.Sample{now_ms = WH_STAGE_MS}, cmd, false)
}

@(private = "file")
wh_stage_reserve :: proc(t: ^testing.T, g: ^Wh_Stage) -> (key: rs.Key, ok: bool) {
	if !testing.expect_value(t, wh_stage_adv(g, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	act := rs.active_view(g.s.head)
	if !testing.expect(t, len(act) > 0) {return {}, false}
	return act[len(act) - 1].key, true
}

// The literal source step is committed and the window is open afterwards.
@(private = "file")
wh_stage_source :: proc(t: ^testing.T, g: ^Wh_Stage) -> bool {
	key, ok := wh_stage_reserve(t, g)
	if !ok {return false}
	if !testing.expect_value(t, wh_stage_adv(g, {event = {op = .Dispatch, key = key}}), Adv.Committed) {return false}
	cmd := rs.Command{event = {op = .Complete, key = key, outcome = .Success}}
	return testing.expect_value(t, wh_stage_adv(g, cmd), Adv.Committed)
}

@(private = "file")
wh_receipt_path :: proc(fx: ^Wh_Fix) -> string {
	hname := wh_host_name(7)
	path, _ := strings.concatenate([]string{fx.root, "/", string(hname[:]), "/receipt"})
	return path
}

@(test)
window_host_admits_the_typed_mode_and_refuses_invalid_forms :: proc(t: ^testing.T) {
	fx: Wh_Fix
	if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"pass"}`, `"a"`, 1)) {return}
	defer wh_free(&fx)
	// Another operation with the mode is invalid input and touches nothing.
	out, code := wh_run(&fx, wh_request(&fx, .Status, true, false))
	testing.expect(t, out.kind == .Error && report_code(&out) == "usage" && code == 2)
	testing.expect_value(t, fx.ctx.snaps, 0)
	// A model override cannot join the window mode.
	allow := wh_request(&fx, .Run, true, false)
	allow.allow_model = "other"
	out, code = wh_run(&fx, allow)
	testing.expect(t, out.kind == .Error && report_code(&out) == "usage" && code == 2)
	testing.expect_value(t, fx.ctx.snaps, 0)
	out, code = wh_run(&fx, wh_request(&fx, .Run, true, false))
	testing.expect(t, wh_succeeded(out) && code == 0)
}

@(test)
	window_host_pure_run_reopens_by_id_in_both_directions :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"pass"}`, `"a","b","c"`, 2)) {return}
		defer wh_free(&fx)
		out, code := wh_run(&fx, wh_request(&fx, .Run, true, false))
		if !testing.expectf(t, wh_succeeded(out) && code == 0, "run %v %s", out.kind, report_code(&out)) {return}
		revision := out.view.revision
		testing.expect_value(t, int(out.view.used), 5) // source, three workers, join
		// Status and cancel serve the mode by ID and change nothing.
		// Cancel of a run that already succeeded keeps the public exit rule:
		// only a cancelled run exits 0, so the frozen head reports 1.
		for op in ([?]Operation{.Status, .Cancel}) {
			again, acode := wh_run(&fx, wh_request(&fx, op, false, false))
			want := 0 if op == .Status else 1
			testing.expectf(t, wh_succeeded(again) && acode == want && again.view.revision == revision, "%v code %d", op, acode)
		}
		testing.expect_value(t, wh_starts(&fx), 0)
		// Resume with the flag is idempotent on a frozen head.
		again, acode := wh_run(&fx, wh_request(&fx, .Resume, true, false))
		testing.expect(t, wh_succeeded(again) && acode == 0 && again.view.revision == revision)
		// Wrong mode in either direction is refused before any mutation.
		bare, _ := wh_run(&fx, wh_request(&fx, .Resume, false, false))
		testing.expect(t, bare.kind == .Error)
		// A grant for a pure plan is denied.
		granted, _ := wh_run(&fx, wh_request(&fx, .Resume, true, true))
		testing.expect(t, granted.kind == .Error && report_code(&granted) == "denied")
		testing.expect_value(t, wh_starts(&fx), 0)
		// A malformed grant is a usage error, distinct from the denial.
		broken := wh_request(&fx, .Resume, true, true)
		broken.grant = {}
		bad, _ := wh_run(&fx, broken)
		testing.expect(t, bad.kind == .Error && report_code(&bad) == "usage")
		// The journal is immutable across both refusals.
		kept, kcode := wh_run(&fx, wh_request(&fx, .Status, false, false))
		testing.expect(t, wh_succeeded(kept) && kcode == 0 && kept.view.revision == revision)
		// The same ID cannot be created twice.
		dup, _ := wh_run(&fx, wh_request(&fx, .Run, true, false))
		testing.expect(t, dup.kind == .Error)
		final, _ := wh_run(&fx, wh_request(&fx, .Status, false, false))
		testing.expect(t, wh_succeeded(final) && final.view.revision == revision)
	}

	@(test)
	window_host_empty_window_commits_source_and_join_only :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"pass"}`, ``, 1)) {return}
		defer wh_free(&fx)
		out, code := wh_run(&fx, wh_request(&fx, .Run, true, false))
		testing.expectf(t, wh_succeeded(out) && code == 0, "%v %s", out.kind, report_code(&out))
		testing.expect_value(t, int(out.view.used), 2)
	}

	@(test)
	window_host_refuses_bad_admission_before_any_write :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"pass"}`, `"a"`, 1)) {return}
		defer wh_free(&fx)
		// A pure plan takes no grant.
		out, code := wh_run(&fx, wh_request(&fx, .Run, true, true))
		testing.expect(t, out.kind == .Error && report_code(&out) == "denied" && code != 0)
		testing.expect_value(t, wh_starts(&fx), 0)
		// A malformed grant is a usage error and creates nothing either.
		broken := wh_request(&fx, .Run, true, true)
		broken.grant = {}
		out, code = wh_run(&fx, broken)
		testing.expect(t, out.kind == .Error && report_code(&out) == "usage" && code == 2)
		// A legacy format is not a window plan.
		delete(fx.ctx.source)
		fx.ctx.source, _ = strings.clone(WH_LEGACY)
		out, code = wh_run(&fx, wh_request(&fx, .Run, true, false))
		testing.expect(t, out.kind == .Error && code != 0)
		// Nothing was created, so the same ID is still free for a valid plan.
		delete(fx.ctx.source)
		fx.ctx.source = wh_doc(`{"id":"w","kind":"pass"}`, `"a"`, 1)
		out, code = wh_run(&fx, wh_request(&fx, .Run, true, false))
		testing.expectf(t, wh_succeeded(out) && code == 0, "%v %s", out.kind, report_code(&out))
	}

	@(test)
	window_host_agent_run_starts_once_per_index_and_checks_the_grant :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"agent"}`, `"a","b","c"`, 2)) {return}
		defer wh_free(&fx)
		// No grant for agents is denied before anything exists.
		out, _ := wh_run(&fx, wh_request(&fx, .Run, true, false))
		testing.expect(t, out.kind == .Error && report_code(&out) == "denied")
		testing.expect_value(t, wh_starts(&fx), 0)
		out, _ = wh_run(&fx, wh_request(&fx, .Run, true, true))
		if !testing.expectf(t, wh_succeeded(out), "run %v %s", out.kind, report_code(&out)) {return}
		testing.expect_value(t, wh_starts(&fx), 3)
		revision := out.view.revision
		// Resume without or with another grant never launches again.
		again, _ := wh_run(&fx, wh_request(&fx, .Resume, true, false))
		testing.expect(t, wh_succeeded(again) && again.view.revision == revision)
		other := wh_request(&fx, .Resume, true, true)
		other.grant.home = fx.root
		bad, _ := wh_run(&fx, other)
		testing.expect(t, bad.kind == .Error && report_code(&bad) == "denied")
		same, _ := wh_run(&fx, wh_request(&fx, .Resume, true, true))
		testing.expect(t, wh_succeeded(same) && same.view.revision == revision)
		testing.expect_value(t, wh_starts(&fx), 3)
	}

	@(test)
	window_host_cancel_before_the_first_start_freezes_without_launch :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"agent"}`, `"a","b"`, 2)) {return}
		defer wh_free(&fx)
		fx.ctx.cancel = true
		out, _ := wh_run(&fx, wh_request(&fx, .Run, true, true))
		testing.expectf(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == WH_CANCELLED, "%v %s", out.kind, report_code(&out))
		testing.expect_value(t, wh_starts(&fx), 0)
		fx.ctx.cancel = false
		// A later resume with the grant must not launch a frozen run.
		again, _ := wh_run(&fx, wh_request(&fx, .Resume, true, true))
		testing.expect(t, again.kind == .View_Report && again.view.terminal.cause == WH_CANCELLED)
		testing.expect_value(t, wh_starts(&fx), 0)
	}

	// A resume without the sealed grant on a nonterminal agent run is denied
	// before the receipt repair, so the receipt bytes and the head stay as found.
	@(private = "file")
	wh_denied_resume_keeps_receipt :: proc(t: ^testing.T, stale: bool) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"agent"}`, `"a","b"`, 2)) {return}
		defer wh_free(&fx)
		path := wh_receipt_path(&fx)
		defer delete(path)
		g: Wh_Stage
		staged := wh_stage_open(t, &fx, &g)
		revision: u64
		old: []u8
		defer delete(old)
		if staged {
			if stale {
				data, rerr := os.read_entire_file_from_path(path, context.allocator)
				if testing.expect(t, rerr == nil) {old = data}
			}
			if wh_stage_source(t, &g) {
				_, staged = wh_stage_reserve(t, &g)
			} else {
				staged = false
			}
			revision = g.s.head.revision
		}
		wh_stage_close(&g)
		if !staged {return}
		if stale {
			restored := old != nil && os.write_entire_file_from_string(path, string(old), {.Read_User, .Write_User}) == nil
			if !testing.expect(t, restored, "the stale receipt is restored") {return}
		} else {
			if !testing.expect(t, os.remove(path) == nil) {return}
		}
		before, berr := os.read_entire_file_from_path(path, context.allocator)
		defer delete(before)
		testing.expect_value(t, berr == nil, stale)

		out, code := wh_run(&fx, wh_request(&fx, .Resume, true, false))
		testing.expect(t, out.kind == .Error && report_code(&out) == "denied" && code != 0)
		testing.expect_value(t, wh_starts(&fx), 0)

		after, aerr := os.read_entire_file_from_path(path, context.allocator)
		defer delete(after)
		testing.expect_value(t, aerr == nil, stale)
		testing.expect(t, string(after) == string(before), "the receipt bytes are untouched")
		// Nothing advanced: the confirmed head is the staged one and still open.
		status, scode := wh_run(&fx, wh_request(&fx, .Status, false, false))
		testing.expect(t, status.kind == .View_Report && !status.view.has_terminal && scode == 0)
		testing.expect_value(t, status.view.revision, revision)
		after2, aerr2 := os.read_entire_file_from_path(path, context.allocator)
		defer delete(after2)
		testing.expect_value(t, aerr2 == nil, stale)
		testing.expect(t, string(after2) == string(before), "status writes nothing either")
	}

	@(test)
	window_host_unauthorized_resume_preserves_missing_or_stale_receipt :: proc(t: ^testing.T) {
		wh_denied_resume_keeps_receipt(t, false)
		wh_denied_resume_keeps_receipt(t, true)
	}

	// Cancel of a staged nonterminal run with a Reserved attempt freezes with
	// Cancelled in one commit: no Recover replacement and no launch.
	@(test)
	window_host_cancel_of_a_reserved_run_freezes_cancelled_without_recover :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"agent"}`, `"a","b"`, 2)) {return}
		defer wh_free(&fx)
		g: Wh_Stage
		revision: u64
		staged := wh_stage_open(t, &fx, &g) && wh_stage_source(t, &g)
		if staged {
			_, staged = wh_stage_reserve(t, &g)
			revision = g.s.head.revision
		}
		wh_stage_close(&g)
		if !staged {return}

		out, _ := wh_run(&fx, wh_request(&fx, .Cancel, false, false))
		if !testing.expectf(t, out.kind == .View_Report && out.view.has_terminal, "%v %s", out.kind, report_code(&out)) {return}
		testing.expect_value(t, out.view.terminal.cause, WH_CANCELLED)
		testing.expect_value(t, out.view.revision, revision + 1)
		testing.expect_value(t, wh_starts(&fx), 0)
	}

	// One transient clock loss authorizes the safety only resume. The stop uses
	// that very sample, so no agent starts and no Recover replacement commits.
	@(test)
	window_host_transient_clock_loss_stops_a_reserved_run_without_recover :: proc(t: ^testing.T) {
		fx: Wh_Fix
		if !wh_make(t, &fx, wh_doc(`{"id":"w","kind":"agent"}`, `"a","b"`, 2)) {return}
		defer wh_free(&fx)
		g: Wh_Stage
		revision: u64
		staged := wh_stage_open(t, &fx, &g) && wh_stage_source(t, &g)
		if staged {
			_, staged = wh_stage_reserve(t, &g)
			revision = g.s.head.revision
		}
		wh_stage_close(&g)
		if !staged {return}

		fx.ctx.boot_glitch = true
		out, _ := wh_run(&fx, wh_request(&fx, .Resume, true, false))
		testing.expect(t, !fx.ctx.boot_glitch, "the loss was sampled exactly once")
		if !testing.expectf(t, out.kind == .View_Report && out.view.has_terminal, "%v %s", out.kind, report_code(&out)) {return}
		testing.expect_value(t, out.view.terminal.cause, rs.Cause.Timeout)
		// Exactly one committed stop. A Recover replacement would add a record.
		testing.expect_value(t, out.view.revision, revision + 1)
		testing.expect_value(t, wh_starts(&fx), 0)
		// The frozen head is stable on a later resume and still starts nothing.
		again, _ := wh_run(&fx, wh_request(&fx, .Resume, true, false))
		testing.expect(t, again.kind == .View_Report && again.view.revision == out.view.revision)
		testing.expect_value(t, wh_starts(&fx), 0)
	}
