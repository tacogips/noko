#+build darwin
#+test
package runhost

// Tests of the per-attempt window driver. They use a real private store under
// .raven, the real journal, the real effect pool and an offline fake claude
// script written to a private directory. Pure plans need no process. No
// network, provider or live data is used. Every case creates its own run.

import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:sync"
import "core:testing"
import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
WD_A :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},`
@(private = "file")
WD_B :: `,{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[`
@(private = "file")
WD_PASS :: `{"id":"w","kind":"pass"}`
@(private = "file")
WD_AGENT :: `{"id":"w","kind":"agent"}`
@(private = "file")
WD_BOOT :: [16]u8{9, 8, 7, 6, 5, 4, 3, 2, 1, 2, 3, 4, 5, 6, 7, 8}
@(private = "file")
WD_RUN :: u64(7)
@(private = "file")
WD_SCRIPT :: `#!/bin/sh
/bin/cat >/dev/null
printf 'x\n' >> "$HOME/starts"
printf '%s\n' '{"type":"system","subtype":"init","session_id":"sess-1","model":"claude-test-1"}'
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"ok","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":200000}},"stop_reason":"end_turn"}'
`

@(private = "file")
Wd_Fix :: struct {
	tmpl:   [posix.PATH_MAX + 1]u8,
	btmpl:  [posix.PATH_MAX + 1]u8,
	root:   string,
	bin:    string,
	exe:    string,
	src:    string,
	out:    Report,
	pin:    Window_Pin,
	pinned: bool,
	s:      ^Session,
	j:      Window_Journal,
	now:    u64,
	cancel: bool,
	agent:  bool,
	limit:  u32,
	grant:  fr.Grant,
	fp:     [32]u8,
}

@(private = "file")
wd_now :: proc(ctx: rawptr) -> (u64, bool) {
	fx := (^Wd_Fix)(ctx)
	return intrinsics.atomic_add(&fx.now, 1) + 1, true
}

@(private = "file")
wd_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	return WD_BOOT, true
}

@(private = "file")
wd_signalled :: proc(ctx: rawptr) -> bool {
	return (^Wd_Fix)(ctx).cancel
}

@(private = "file")
wd_request :: proc(fx: ^Wd_Fix) -> Request {
	req := Request {
		op = .Run, verb = "run", root = fx.root, run_id = WD_RUN, file = "/tmp/f.json",
		max_steps = fx.limit, deadline_ms = fr.DEFAULT_DEADLINE_MS, durable_window = true,
	}
	if fx.agent {
		req.has_grant = true
		req.grant = fx.grant
	}
	return req
}

@(private = "file")
wd_close :: proc(fx: ^Wd_Fix) {
	window_journal_release(&fx.j)
	if fx.s != nil {
		cleanup_session(fx.s)
		fx.s = nil
	}
}

@(private = "file")
wd_free :: proc(fx: ^Wd_Fix) {
	if fx == nil {return}
	wd_close(fx)
	if fx.pinned {window_pin_release(&fx.pin)}
	delete(fx.src)
	delete(fx.exe)
	free(fx)
}

// A new session on the fixture store, as in the journal tests. With `create` it
// stages source and binding. Otherwise it reads the pin back as a resume does.
@(private = "file")
wd_session :: proc(t: ^testing.T, fx: ^Wd_Fix, create: bool) -> bool {
	wd_close(fx)
	s, err := new(Session)
	if err != nil {return false}
	fx.s = s
	s.a = context.allocator
	s.platform = Platform{ctx = fx, now_ms = wd_now, boot_uuid = wd_boot, signalled = wd_signalled, wait_ms = fake_wait}
	s.req = wd_request(fx)
	s.has_grant, s.grant = fx.agent, fx.grant
	s.out = &fx.out
	s.out^ = {}
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.boot = WD_BOOT
	s.result_ctx.host_fd = -1
	s.ws_a, _ = new(rs.Workspace)
	s.ws_b, _ = new(rs.Workspace)
	s.input_copy, _ = make([]u8, fr.MAX_JOINED_BYTES)
	if s.ws_a == nil || s.ws_b == nil || s.input_copy == nil {return false}
	root_fd, device, inode, wreason := walk_root(fx.root)
	if !testing.expect_value(t, wreason, st.Reason.None) {return false}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	if ist := acquire_owner(s); !testing.expect_value(t, ist.reason, st.Reason.None) {return false}
	idname := id_hex(WD_RUN)
	hname: [18]u8
	copy(hname[:2], "h-")
	copy(hname[2:], idname[:])
	hreason: st.Reason
	if create {
		s.host_fd, hreason = make_host_dir(s.root_fd, string(hname[:]))
	} else {
		s.host_fd, hreason = open_named_dir(s.root_fd, string(hname[:]))
	}
	if !testing.expect_value(t, hreason, st.Reason.None) {return false}
	if create {
		seal, sealed := window_seal(&fx.pin, transmute([]u8)fx.src, wd_request(fx), WD_BOOT, 1000)
		if !testing.expect(t, sealed) {return false}
		s.header, s.identity, s.binding_bytes = seal.header, seal.header.identity, seal.binding
		if !testing.expect_value(t, write_immutable(s.host_fd, "source", transmute([]u8)fx.src, device), st.Reason.None) {return false}
		if !testing.expect_value(t, write_immutable(s.host_fd, "binding", seal.binding[:], device), st.Reason.None) {return false}
	} else {
		n, breason := read_private_file(s.host_fd, "binding", s.binding_bytes[:], BINDING_BYTES, device)
		if !testing.expect(t, breason == .None && n == BINDING_BYTES) {return false}
		re, reason, code, ok := window_read_pin(s, s.binding_bytes[:])
		if !testing.expectf(t, ok, "pin %v %v", reason, code) {return false}
		window_pin_release(&fx.pin)
		fx.pin = re.pin
		s.header, s.identity, s.boot = re.header, re.header.identity, re.boot
	}
	s.result_ctx = {host_fd = s.host_fd, device = device, identity = s.identity}
	view, vok := local.window_owner_view(&fx.pin.owner)
	if !testing.expect(t, vok) {return false}
	return testing.expect(t, window_journal_init(&fx.j, s, view, context.allocator))
}

@(private = "file")
wd_make :: proc(t: ^testing.T, items: string, c: int, agent: bool, limit: u32 = fr.MAX_BUDGET) -> ^Wd_Fix {
	fx := new(Wd_Fix)
	fx.agent, fx.limit = agent, limit
	sync.atomic_store(&fx.now, 1000)
	cc := "1" if c == 1 else "2"
	worker := WD_AGENT if agent else WD_PASS
	doc, derr := strings.concatenate([]string{WD_A, worker, WD_B, items, `],"concurrency":`, cc, `,"window":true}}}]}`})
	if derr != nil {
		free(fx)
		return nil
	}
	fx.src = doc
	fx.root = fixture_store(t, &fx.tmpl, "/rh-wd-XXXXXX")
	if agent {
		fx.bin = fixture_store(t, &fx.btmpl, "/rh-wd-bin-XXXXXX")
		fx.exe, _ = strings.concatenate([]string{fx.bin, "/worker"})
		if !testing.expect(t, os.write_entire_file_from_string(fx.exe, WD_SCRIPT, {.Read_User, .Write_User, .Execute_User}) == nil) {
			wd_free(fx)
			return nil
		}
		fx.grant = fr.Grant{executable = fx.exe, working_dir = fx.bin, home = fx.bin}
	}
	fx.fp = grant_fingerprint(agent, fx.grant)
	pin, code := window_pin_open(transmute([]u8)fx.src, agent, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {
		wd_free(fx)
		return nil
	}
	fx.pin, fx.pinned = pin, true
	if !wd_session(t, fx, true) || !testing.expectf(t, window_journal_create(&fx.j), "create failed: %v", string(fx.out.code[:fx.out.code_len])) {
		wd_free(fx)
		return nil
	}
	return fx
}

@(private = "file")
wd_adv :: proc(fx: ^Wd_Fix, cmd: rs.Command) -> Adv {
	sample := rs.Sample{now_ms = intrinsics.atomic_add(&fx.now, 1) + 1}
	return window_journal_advance(&fx.j, sample, cmd, false)
}

@(private = "file")
wd_reserve :: proc(t: ^testing.T, fx: ^Wd_Fix) -> (key: rs.Key, ok: bool) {
	if !testing.expect_value(t, wd_adv(fx, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	act := rs.active_view(fx.s.head)
	if !testing.expect(t, len(act) > 0) {return {}, false}
	return act[len(act) - 1].key, true
}

@(private = "file")
wd_dispatch :: proc(t: ^testing.T, fx: ^Wd_Fix, key: rs.Key) -> bool {
	return testing.expect_value(t, wd_adv(fx, {event = {op = .Dispatch, key = key}}), Adv.Committed)
}

// Source Reserve, Dispatch and Complete. The window is open afterwards.
@(private = "file")
wd_source :: proc(t: ^testing.T, fx: ^Wd_Fix) -> bool {
	key, ok := wd_reserve(t, fx)
	if !ok || !wd_dispatch(t, fx, key) {return false}
	cmd := rs.Command{event = {op = .Complete, key = key, outcome = .Success}}
	return testing.expect_value(t, wd_adv(fx, cmd), Adv.Committed)
}

@(private = "file")
wd_store_revision :: proc(fx: ^Wd_Fix) -> u64 {
	summary, ist := st.inspect(&fx.s.owner, fx.s.token, fx.s.identity, 0, {})
	if ist.reason != .None {return 0}
	return summary.revision
}

@(private = "file")
wd_starts :: proc(fx: ^Wd_Fix) -> int {
	path, err := strings.concatenate([]string{fx.bin, "/starts"})
	if err != nil {return -1}
	defer delete(path)
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {return 0}
	defer delete(data)
	n := 0
	for b in data {
		if b == '\n' {n += 1}
	}
	return n
}

@(private = "file")
wd_receipt_ok :: proc(fx: ^Wd_Fix) -> bool {
	buf: [RECEIPT_BYTES]u8
	n, reason := read_private_file(fx.s.host_fd, "receipt", buf[:], RECEIPT_BYTES, fx.s.device)
	if reason != .None || n != RECEIPT_BYTES {return false}
	rc, ok := decode_receipt(buf[:])
	return ok && rc.revision == fx.s.head.revision && rc.terminal == fx.s.head.terminal
}

@(private = "file")
wd_reopen :: proc(t: ^testing.T, fx: ^Wd_Fix) -> bool {
	return wd_session(t, fx, false) && testing.expect(t, window_journal_reopen(&fx.j))
}

@(test)
window_driver_pure_run_reaches_exact_join_and_receipt :: proc(t: ^testing.T) {
	// Exactly N + 2 steps for N of 3.
	fx := wd_make(t, `"a","b","c"`, 2, false, 5)
	if fx == nil {return}
	defer wd_free(fx)
	stats: Window_Stats
	got := window_drive(&fx.j, &fx.pin, fx.fp, &stats)
	testing.expect_value(t, got, Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
	testing.expect(t, fx.s.head.terminal.sink == ref_of(transmute([]u8)string(`["a","b","c"]`)))
	testing.expect_value(t, fx.s.head.scheduler.used, u32(5))
	testing.expect_value(t, wd_store_revision(fx), fx.s.head.revision)
	testing.expect(t, wd_receipt_ok(fx), "the confirmed receipt carries the terminal")
	testing.expect(t, stats.starts == 0 && stats.live == 0 && fx.s.pool == nil)
}

@(test)
window_driver_empty_window_joins_an_empty_array :: proc(t: ^testing.T) {
	fx := wd_make(t, ``, 2, false)
	if fx == nil {return}
	defer wd_free(fx)
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp), Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
	testing.expect(t, fx.s.head.terminal.sink == ref_of(transmute([]u8)string(`[]`)))
}

@(test)
window_driver_one_short_budget_starts_nothing :: proc(t: ^testing.T) {
	// N of 3 needs 5. Four commits Step_Limit at the source Reserve.
	fx := wd_make(t, `"a","b","c"`, 2, true, 4)
	if fx == nil {return}
	defer wd_free(fx)
	stats: Window_Stats
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Step_Limit)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0)
}

@(test)
window_driver_agent_workers_start_once_each_and_are_reaped :: proc(t: ^testing.T) {
	for c in 1 ..= 2 {
		fx := wd_make(t, `"a","b","c"`, c, true)
		if fx == nil {return}
		stats: Window_Stats
		got := window_drive(&fx.j, &fx.pin, fx.fp, &stats)
		testing.expect_value(t, got, Window_Drive.Terminal)
		testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
		// Equal values stay distinct and keep their index order.
		testing.expect(t, fx.s.head.terminal.sink == ref_of(transmute([]u8)string(`["ok","ok","ok"]`)))
		testing.expect_value(t, stats.starts, u32(3))
		testing.expect_value(t, stats.reaps, u32(3))
		testing.expect(t, stats.live == 0 && stats.peak >= 1 && stats.peak <= u32(c))
		testing.expect_value(t, wd_starts(fx), 3)
		testing.expect(t, fx.s.pool == nil, "every job is joined and the pool released")
		testing.expect_value(t, wd_store_revision(fx), fx.s.head.revision)
		testing.expect(t, wd_receipt_ok(fx))
		wd_free(fx)
	}
}

@(test)
window_driver_missing_or_wrong_grant_never_starts :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b"`, 2, true)
	if fx == nil {return}
	defer wd_free(fx)
	revision := fx.s.head.revision
	// Absent authority runs safety recovery only. The fresh run has nothing to do.
	fx.s.has_grant = false
	stats: Window_Stats
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Recovered)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0 && fx.s.head.revision == revision)
	// A wrong grant is denied before any write.
	fx.s.has_grant = true
	fx.s.grant.model = "other"
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Denied)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0 && fx.s.head.revision == revision)
	testing.expect_value(t, wd_store_revision(fx), revision)
	testing.expect_value(t, report_code(&fx.out), "denied")
}

@(test)
window_driver_cancel_before_start_freezes_without_launch :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b","c"`, 2, true)
	if fx == nil {return}
	defer wd_free(fx)
	fx.cancel = true
	stats: Window_Stats
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Cancelled)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0)
	testing.expect(t, wd_receipt_ok(fx))
}

@(test)
window_driver_restart_replaces_reserved_and_runs_to_the_join :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b","c"`, 2, false)
	if fx == nil {return}
	defer wd_free(fx)
	if !wd_source(t, fx) {return}
	k0, ok0 := wd_reserve(t, fx)
	k1, ok1 := wd_reserve(t, fx)
	if !ok0 || !ok1 {return}
	// A new acquisition. FILE is not consulted, the pin is read from the host dir.
	if !wd_reopen(t, fx) {return}
	testing.expect(t, fx.s.owner.recovery_required)
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp), Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
	testing.expect(t, fx.s.head.terminal.sink == ref_of(transmute([]u8)string(`["a","b","c"]`)))
	// Serials were kept, so the replacement debited nothing.
	testing.expect_value(t, fx.s.head.scheduler.used, u32(5))
	testing.expect(t, k0.ticket.serial != k1.ticket.serial)
}

@(test)
window_driver_restart_with_dispatched_sibling_is_ambiguous_and_never_repeats :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b","c"`, 2, true)
	if fx == nil {return}
	defer wd_free(fx)
	if !wd_source(t, fx) {return}
	k0, ok0 := wd_reserve(t, fx)
	_, ok1 := wd_reserve(t, fx)
	if !ok0 || !ok1 || !wd_dispatch(t, fx, k0) {return}
	if !wd_reopen(t, fx) {return}
	stats: Window_Stats
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Terminal)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Ambiguous)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0, "a dispatched attempt is never started again")
	testing.expect(t, wd_receipt_ok(fx))
}

@(test)
window_driver_grant_free_resume_recovers_without_a_start :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b"`, 2, true)
	if fx == nil {return}
	defer wd_free(fx)
	if !wd_source(t, fx) {return}
	if _, ok := wd_reserve(t, fx); !ok {return}
	if !wd_reopen(t, fx) {return}
	fx.s.has_grant = false
	stats: Window_Stats
	testing.expect_value(t, window_drive(&fx.j, &fx.pin, fx.fp, &stats), Window_Drive.Recovered)
	testing.expect(t, stats.starts == 0 && wd_starts(fx) == 0)
	testing.expect(t, !fx.s.owner.recovery_required, "the recovery record fenced the takeover")
	act := rs.active_view(fx.s.head)
	testing.expect(t, len(act) == 1 && act[0].phase == .Reserved)
}

@(test)
window_driver_stale_forged_and_duplicate_replies_change_nothing :: proc(t: ^testing.T) {
	fx := wd_make(t, `"a","b"`, 2, false)
	if fx == nil {return}
	defer wd_free(fx)
	if !wd_source(t, fx) {return}
	k0, ok := wd_reserve(t, fx)
	if !ok || !wd_dispatch(t, fx, k0) {return}
	s := fx.s
	entry, found := window_journal_entry(&fx.j, k0)
	if !testing.expect(t, found) {return}
	gen, gen_ok := next_generation(s)
	if !testing.expect(t, gen_ok) {return}
	env := Envelope{slot_generation = gen, owner_token = s.token, key = k0, dispatch_revision = entry.dispatch_revision}
	s.slots[0] = Slot_State {
		in_use = true,
		env = env,
		right = {key = k0, owner_token = s.token, slot_generation = gen, dispatch_revision = entry.dispatch_revision, spent = true, present = true},
	}
	d := Window_Driver{j = &fx.j, pin = &fx.pin, grant_fp = fx.fp}
	revision, store := s.head.revision, wd_store_revision(fx)
	for m in 0 ..< 8 {
		bad := env
		switch m {
		case 0: bad.owner_token += 1
		case 1: bad.owner_token = 0
		case 2: bad.key.attempt += 1
		case 3: bad.key.ticket.serial += 1
		case 4: bad.key.ticket.item += 1
		case 5: bad.key.identity.policy[0] ~= 1
		case 6: bad.dispatch_revision += 1
		case 7: bad.slot_generation += 1
		}
		testing.expect_value(t, window_drive_deliver(&d, bad, .Success, nil), Adv.Stale)
		testing.expect(t, s.head.revision == revision && wd_store_revision(fx) == store, "a forged reply writes nothing")
	}
	// The genuine reply commits once. The same reply again is stale.
	testing.expect_value(t, window_drive_deliver(&d, env, .Success, nil), Adv.Committed)
	testing.expect_value(t, s.head.revision, revision + 1)
	testing.expect_value(t, window_drive_deliver(&d, env, .Success, nil), Adv.Stale)
	testing.expect_value(t, s.head.revision, revision + 1)
	testing.expect_value(t, wd_store_revision(fx), revision + 1)
}
