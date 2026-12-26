#+build darwin
#+test
package runhost

// Native tests of the window journal bridge. They use a real private store in
// an isolated scratch directory under .raven, the real runstore window entry
// points, the real runstate fold and the real receipt files. Nothing is started
// and no network or provider is used. Every case creates its own run.

import "base:runtime"
import "core:mem"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
WJ_A :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},`
@(private = "file")
WJ_B :: `,{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[`
@(private = "file")
WJ_PASS :: `{"id":"w","kind":"pass"}`
@(private = "file")
WJ_AGENT :: `{"id":"w","kind":"agent"}`
@(private = "file")
WJ_BOOT :: [16]u8{9, 8, 7, 6, 5, 4, 3, 2, 1, 2, 3, 4, 5, 6, 7, 8}
@(private = "file")
WJ_RUN :: u64(7)

@(private = "file")
Wj_Fix :: struct {
	tmpl: [posix.PATH_MAX + 1]u8,
	root: string,
	src:  string,
	out:  Report,
	pin:  Window_Pin,
	pinned: bool,
	s:    ^Session,
	j:    Window_Journal,
	now:  u64,
	agent: bool,
	cancel_sync: bool, // raise cancellation right after the result sync
	barriers: int, // every barrier the host hit
}

// Raises a cancellation request after the staged bytes are durable.
@(private = "file")
wj_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
	fx := (^Wj_Fix)(ctx)
	fx.barriers += 1
	if fx.cancel_sync && point == .After_Result_Sync && fx.s != nil {
		fx.s.force_cancel = true
	}
}

@(private = "file")
wj_now :: proc(ctx: rawptr) -> (u64, bool) {
	return (^Wj_Fix)(ctx).now, true
}

@(private = "file")
wj_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	return WJ_BOOT, true
}

@(private = "file")
wj_grant :: proc() -> fr.Grant {
	args := [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home", "f"}
	dec, _ := fr.decide(args[:])
	return dec.grant
}

@(private = "file")
wj_request :: proc(fx: ^Wj_Fix) -> Request {
	req := Request {
		op = .Run, verb = "run", root = fx.root, run_id = WJ_RUN, file = "/tmp/f.json",
		max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS, durable_window = true,
	}
	if fx.agent {
		req.has_grant = true
		req.grant = wj_grant()
	}
	return req
}

// Frees everything the fixture owns, in reverse order. Safe after a failure.
@(private = "file")
wj_close :: proc(fx: ^Wj_Fix) {
	window_journal_release(&fx.j)
	if fx.s != nil {
		cleanup_session(fx.s)
		fx.s = nil
	}
}

@(private = "file")
wj_free :: proc(fx: ^Wj_Fix) {
	if fx == nil {return}
	wj_close(fx)
	if fx.pinned {window_pin_release(&fx.pin)}
	delete(fx.src)
	free(fx)
}

// A new session on the fixture store. With `create` it makes the host directory
// and stages source and binding. Otherwise it reopens them and reads the pin
// back from the staged bytes, as a resume does. The journal is initialized.
@(private = "file")
wj_session :: proc(t: ^testing.T, fx: ^Wj_Fix, create: bool) -> bool {
	wj_close(fx)
	s, err := new(Session)
	if err != nil {return false}
	fx.s = s
	s.a = context.allocator
	s.platform = Platform{ctx = fx, now_ms = wj_now, boot_uuid = wj_boot, signalled = fake_signalled, wait_ms = fake_wait, barrier = wj_barrier}
	s.req = wj_request(fx)
	s.out = &fx.out
	s.out^ = {}
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.boot = WJ_BOOT
	s.result_ctx.host_fd = -1
	s.ws_a, _ = new(rs.Workspace)
	s.ws_b, _ = new(rs.Workspace)
	s.input_copy, _ = make([]u8, fr.MAX_JOINED_BYTES)
	if s.ws_a == nil || s.ws_b == nil || s.input_copy == nil {return false}
	root_fd, device, inode, wreason := walk_root(fx.root)
	if !testing.expect_value(t, wreason, st.Reason.None) {return false}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	if ist := acquire_owner(s); !testing.expect_value(t, ist.reason, st.Reason.None) {return false}
	idname := id_hex(WJ_RUN)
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
		req := wj_request(fx)
		seal, sealed := window_seal(&fx.pin, transmute([]u8)fx.src, req, WJ_BOOT, 1000)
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
wj_make :: proc(t: ^testing.T, items: string, c: int, agent: bool) -> ^Wj_Fix {
	fx := new(Wj_Fix)
	fx.agent = agent
	fx.now = 1000
	cc := "1" if c == 1 else "2"
	worker := WJ_AGENT if agent else WJ_PASS
	doc, derr := strings.concatenate([]string{WJ_A, worker, WJ_B, items, `],"concurrency":`, cc, `,"window":true}}}]}`})
	if derr != nil {
		free(fx)
		return nil
	}
	fx.src = doc
	fx.root = fixture_store(t, &fx.tmpl, "/rh-wj-XXXXXX")
	pin, code := window_pin_open(transmute([]u8)fx.src, agent, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {
		wj_free(fx)
		return nil
	}
	fx.pin, fx.pinned = pin, true
	if !wj_session(t, fx, true) || !testing.expectf(t, window_journal_create(&fx.j), "create failed: %v", string(fx.out.code[:fx.out.code_len])) {
		wj_free(fx)
		return nil
	}
	return fx
}

@(private = "file")
wj_adv :: proc(fx: ^Wj_Fix, cmd: rs.Command) -> Adv {
	fx.now += 1
	return window_journal_advance(&fx.j, rs.Sample{now_ms = fx.now}, cmd, false)
}

@(private = "file")
wj_reserve :: proc(t: ^testing.T, fx: ^Wj_Fix) -> (key: rs.Key, ok: bool) {
	if !testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	act := rs.active_view(fx.s.head)
	if !testing.expect(t, len(act) > 0) {return {}, false}
	return act[len(act) - 1].key, true
}

@(private = "file")
wj_dispatch :: proc(t: ^testing.T, fx: ^Wj_Fix, key: rs.Key) -> bool {
	return testing.expect_value(t, wj_adv(fx, {event = {op = .Dispatch, key = key}}), Adv.Committed)
}

@(private = "file")
wj_complete :: proc(t: ^testing.T, fx: ^Wj_Fix, key: rs.Key, payload: []u8 = nil) -> bool {
	cmd := rs.Command{event = {op = .Complete, key = key, outcome = .Success}, payload = payload}
	return testing.expect_value(t, wj_adv(fx, cmd), Adv.Committed)
}

@(private = "file")
wj_step :: proc(t: ^testing.T, fx: ^Wj_Fix, payload: []u8 = nil) -> (key: rs.Key, ok: bool) {
	key, ok = wj_reserve(t, fx)
	return key, ok && wj_dispatch(t, fx, key) && wj_complete(t, fx, key, payload)
}

// Source Reserve, Dispatch and Complete. The window is open afterwards.
@(private = "file")
wj_source :: proc(t: ^testing.T, fx: ^Wj_Fix) -> bool {
	_, ok := wj_step(t, fx)
	cache := window_journal_head_cache(&fx.j)
	return ok && testing.expect(t, cache != nil && cache.opened)
}

@(private = "file")
wj_store_revision :: proc(fx: ^Wj_Fix) -> u64 {
	summary, ist := st.inspect(&fx.s.owner, fx.s.token, fx.s.identity, 0, {})
	if ist.reason != .None {return 0}
	return summary.revision
}

// Flips the middle byte of the selected journal in place.
@(private = "file")
wj_flip_middle :: proc(t: ^testing.T, fx: ^Wj_Fix) -> bool {
	name := id_hex(WJ_RUN)
	path := fmt.ctprintf("%s/%s/journal", fx.root, string(name[:]))
	fd := posix.open(path, {.RDWR})
	if !testing.expect(t, fd >= 0) {return false}
	defer posix.close(fd)
	info: posix.stat_t
	if !testing.expect(t, posix.fstat(fd, &info) == .OK) {return false}
	at := posix.off_t(info.st_size / 2)
	one: [1]u8
	if !testing.expect(t, posix.pread(fd, raw_data(one[:]), 1, at) == 1) {return false}
	one[0] ~= 1
	return testing.expect(t, posix.pwrite(fd, raw_data(one[:]), 1, at) == 1)
}

@(private = "file")
wj_receipt :: proc(fx: ^Wj_Fix) -> (data: Receipt_Data, ok: bool) {
	buf: [RECEIPT_BYTES]u8
	n, reason := read_private_file(fx.s.host_fd, "receipt", buf[:], RECEIPT_BYTES, fx.s.device)
	if reason != .None || n != RECEIPT_BYTES {return {}, false}
	return decode_receipt(buf[:])
}

@(test)
window_journal_pure_run_commits_swaps_and_publishes_receipts :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b","c"`, 2, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	k0, ok0 := wj_reserve(t, fx)
	k1, ok1 := wj_reserve(t, fx)
	if !ok0 || !ok1 {return}
	// A third Reserve finds both slots live and writes nothing.
	before := fx.s.head.revision
	testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Idle)
	testing.expect_value(t, fx.s.head.revision, before)
	testing.expect(t, wj_dispatch(t, fx, k0) && wj_dispatch(t, fx, k1))
	// The operand of item one is the exact text, and the head matches the store.
	testing.expect_value(t, wj_store_revision(fx), fx.s.head.revision)
	// The live head is owned. With an interior frame changed it is not, and a
	// start observed without ownership is refused.
	testing.expect(t, window_journal_owner_ok(&fx.j))
	if !wj_flip_middle(t, fx) {return}
	refused := Right{key = k1, present = true}
	observed := Start_Observation{live_key = k1, has_live = true, owner_ok = window_journal_owner_ok(&fx.j), has_authority = true, clock_ok = true, remaining_ok = true}
	testing.expect(t, !observed.owner_ok && !consume_start(&refused, observed) && !refused.spent)
	if !wj_flip_middle(t, fx) {return}
	testing.expect(t, window_journal_owner_ok(&fx.j), "the restored image is owned again")
	// Reverse settlement, then a refill into the freed slot without waiting.
	testing.expect(t, wj_complete(t, fx, k1))
	k2, ok2 := wj_reserve(t, fx)
	if !ok2 {return}
	testing.expect_value(t, k2.ticket.item, u32(2))
	testing.expect(t, wj_dispatch(t, fx, k2) && wj_complete(t, fx, k0) && wj_complete(t, fx, k2))
	// The join claims the checked array by index and runs once.
	jk, okj := wj_reserve(t, fx)
	if !okj {return}
	kind, input, iok := window_journal_input(&fx.j, jk)
	testing.expect(t, iok && kind == .Pass && input == `["a","b","c"]`)
	// Forged evidence fails closed. A wrong ref in the head is not an input.
	fx.s.head.input.hash[0] ~= 1
	_, _, forged := window_journal_input(&fx.j, jk)
	testing.expect(t, !forged, "a join input must hash to the committed ref")
	fx.s.head.input.hash[0] ~= 1
	testing.expect(t, wj_dispatch(t, fx, jk) && wj_complete(t, fx, jk))
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
	want := ref_of(transmute([]u8)string(`["a","b","c"]`))
	testing.expect(t, fx.s.head.terminal.sink == want)
	testing.expect_value(t, wj_store_revision(fx), fx.s.head.revision)
	rc, rok := wj_receipt(fx)
	testing.expect(t, rok && rc.revision == fx.s.head.revision && rc.terminal == fx.s.head.terminal)
	// Every append after the create, the terminal one included, was proven by the
	// successor inspection.
	testing.expect_value(t, fx.s.receipt_successor_inspects, fx.s.head.revision - 1)

	// Reopen from the staged bytes. The fold restores caches and slots.
	revision, terminal := fx.s.head.revision, fx.s.head.terminal
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	testing.expect(t, fx.s.head != nil && fx.s.head.revision == revision && fx.s.head.terminal == terminal)
	cache := window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && rs.window_cache_verify(fx.s.head, cache))
	testing.expect(t, window_journal_binding_ok(&fx.j) == .None)
	testing.expect(t, window_journal_owner_ok(&fx.j))
	// The window recheck still pins the frozen source to the committed definition.
	testing.expect_value(t, posix.unlinkat(posix.FD(fx.s.host_fd), "source", {}), posix.result.OK)
	testing.expect_value(t, write_immutable(fx.s.host_fd, "source", transmute([]u8)string("foreign"), fx.s.device), st.Reason.None)
	testing.expect_value(t, window_journal_binding_ok(&fx.j), st.Reason.Policy)
	testing.expect(t, !window_journal_owner_ok(&fx.j))
	testing.expect_value(t, posix.unlinkat(posix.FD(fx.s.host_fd), "source", {}), posix.result.OK)
	testing.expect_value(t, write_immutable(fx.s.host_fd, "source", transmute([]u8)fx.src, fx.s.device), st.Reason.None)
	testing.expect_value(t, window_journal_binding_ok(&fx.j), st.Reason.None)

	// A removed receipt is installed again. A foreign file is kept untouched.
	testing.expect_value(t, posix.unlinkat(posix.FD(fx.s.host_fd), "receipt", {}), posix.result.OK)
	testing.expect(t, window_journal_repair_receipt(&fx.j))
	rc, rok = wj_receipt(fx)
	testing.expect(t, rok && rc.revision == revision)
	testing.expect_value(t, posix.unlinkat(posix.FD(fx.s.host_fd), "receipt", {}), posix.result.OK)
	testing.expect_value(t, write_immutable(fx.s.host_fd, "receipt", transmute([]u8)string("foreign"), fx.s.device), st.Reason.None)
	testing.expect(t, !window_journal_repair_receipt(&fx.j))
	buf: [RECEIPT_BYTES]u8
	n, reason := read_private_file(fx.s.host_fd, "receipt", buf[:], 0, fx.s.device)
	testing.expect(t, reason == .None && n == 7 && string(buf[:n]) == "foreign", "conflicting evidence is preserved")
	testing.expect(t, window_journal_stopped(&fx.j))
}

@(test)
window_journal_recovery_replaces_reserved_and_freezes_dispatched :: proc(t: ^testing.T) {
	// Cut one. Only Reserved attempts. The fence needs one replacement record.
	fx := wj_make(t, `"a","b","c"`, 2, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	k0, ok0 := wj_reserve(t, fx)
	k1, ok1 := wj_reserve(t, fx)
	if !ok0 || !ok1 {return}
	revision := fx.s.head.revision
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	testing.expect(t, fx.s.owner.recovery_required)
	// Ordinary work is refused until recovery ran.
	testing.expect_value(t, wj_adv(fx, {event = {op = .Dispatch, key = k0}}), Adv.Error)
	testing.expect_value(t, fx.s.head.revision, revision)
	fx.now += 1
	testing.expect_value(t, window_journal_recover(&fx.j, rs.Sample{now_ms = fx.now}, false), Adv.Committed)
	testing.expect_value(t, fx.s.head.revision, revision + 1)
	testing.expect(t, fx.s.head.terminal.cause == .None && !fx.s.owner.recovery_required)
	act := rs.active_view(fx.s.head)
	testing.expect_value(t, len(act), 2)
	if len(act) == 2 {
		// Same tickets and serials, new attempts, still Reserved. No right exists.
		testing.expect(t, act[0].key.ticket == k0.ticket && act[1].key.ticket == k1.ticket)
		testing.expect(t, act[0].key.attempt > k0.attempt && act[1].key.attempt > k1.attempt)
		testing.expect(t, act[0].phase == .Reserved && act[1].phase == .Reserved)
		nk := act[0].key
		_, _, input_ok := window_journal_input(&fx.j, nk)
		testing.expect(t, input_ok)
		testing.expect(t, wj_dispatch(t, fx, nk))
		entry, found := window_journal_entry(&fx.j, nk)
		testing.expect(t, found && entry.dispatch_revision == fx.s.head.revision)
		_, stale := window_journal_entry(&fx.j, k0)
		testing.expect(t, !stale, "the old attempt is gone")
	}
	testing.expect(t, window_journal_owner_ok(&fx.j))

	// Cut two. A dispatched sibling freezes the run, and it never repeats.
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	revision = fx.s.head.revision
	fx.now += 1
	testing.expect_value(t, window_journal_recover(&fx.j, rs.Sample{now_ms = fx.now}, false), Adv.Committed)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Ambiguous)
	testing.expect_value(t, fx.s.head.revision, revision + 1)
	testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Frozen)
	rc, rok := wj_receipt(fx)
	testing.expect(t, rok && rc.revision == fx.s.head.revision && rc.terminal.cause == .Ambiguous)
	cache := window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && rs.window_cache_verify(fx.s.head, cache))
}

@(test)
window_journal_recovery_with_nothing_outstanding_releases_the_fence_without_a_write :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b"`, 1, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	_, ok := wj_step(t, fx)
	if !ok {return}
	revision := fx.s.head.revision
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	// Item zero is committed. The restart decision is a refill, no start.
	cache := window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && cache.opened && cache.cursor.window.done == 1)
	testing.expect_value(t, rs.window_cache_item(cache, 0) == nil, false)
	fx.now += 1
	testing.expect_value(t, window_journal_recover(&fx.j, rs.Sample{now_ms = fx.now}, false), Adv.Idle)
	testing.expect(t, !fx.s.owner.recovery_required)
	testing.expect_value(t, wj_store_revision(fx), revision)
	// The run continues after the fence and finishes.
	k1, ok1 := wj_step(t, fx)
	_, okj := wj_step(t, fx)
	testing.expect(t, ok1 && okj && k1.ticket.item == 1)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.Succeeded)
}

@(test)
window_journal_rejects_forged_foreign_and_stale_records :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b"`, 2, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	revision := fx.s.head.revision
	fx.now += 1
	d := window_journal_prepare(&fx.j, rs.Sample{now_ms = fx.now}, {event = {op = .Reserve}})
	if !testing.expect_value(t, d.status, rs.Status.Prepared) {return}
	// Forged issued key, foreign run and foreign policy all fail with no publication.
	forged := d.record
	forged.issued[0].attempt += 1
	testing.expect_value(t, window_journal_append(&fx.j, forged), Adv.Error)
	foreign_run := d.record
	foreign_run.identity.run_id += 1
	testing.expect_value(t, window_journal_append(&fx.j, foreign_run), Adv.Error)
	policy := d.record
	policy.identity.policy[0] ~= 1
	testing.expect_value(t, window_journal_append(&fx.j, policy), Adv.Error)
	jump := d.record
	jump.revision += 1
	testing.expect_value(t, window_journal_append(&fx.j, jump), Adv.Error)
	testing.expect_value(t, fx.s.head.revision, revision)
	testing.expect_value(t, wj_store_revision(fx), revision)
	testing.expect(t, !window_journal_stopped(&fx.j), "a plain refusal does not stop the journal")
	// The genuine record commits once. Its replay is a stale revision.
	testing.expect_value(t, window_journal_append(&fx.j, d.record), Adv.Committed)
	testing.expect_value(t, window_journal_append(&fx.j, d.record), Adv.Error)
	testing.expect_value(t, wj_store_revision(fx), revision + 1)
	testing.expect_value(t, fx.s.head.revision, revision + 1)
	// A forged receipt in a Complete is recomputed and refused.
	key := rs.active_view(fx.s.head)[0].key
	testing.expect(t, wj_dispatch(t, fx, key))
	fx.now += 1
	c := window_journal_prepare(&fx.j, rs.Sample{now_ms = fx.now}, {event = {op = .Complete, key = key, outcome = .Success}})
	if !testing.expect_value(t, c.status, rs.Status.Prepared) {return}
	bad := c.record
	bad.closed[0].output.hash[0] ~= 1
	at := fx.s.head.revision
	testing.expect_value(t, window_journal_append(&fx.j, bad), Adv.Error)
	testing.expect_value(t, fx.s.head.revision, at)
	// Monitored-only replacement is refused both as a command and as a record,
	// with no commit, no receipt change and no barrier.
	hits := fx.barriers
	testing.expect_value(t, wj_adv(fx, {event = {op = .Replace_Reserve, key = key}}), Adv.Stale)
	replace := c.record
	replace.event.op, replace.event.outcome = .Replace_Reserve, .None
	testing.expect_value(t, window_journal_append(&fx.j, replace), Adv.Error)
	for op in ([2]rs.Operation{.Prompt_Reject, .Prompt_Retry}) {
		testing.expect_value(t, wj_adv(fx, {event = {op = op, key = key}}), Adv.Stale)
		forged_prompt := replace
		forged_prompt.event.op = op
		testing.expect_value(t, window_journal_append(&fx.j, forged_prompt), Adv.Error)
	}
	testing.expect_value(t, fx.barriers, hits)
	testing.expect_value(t, fx.s.head.revision, at)
	testing.expect_value(t, wj_store_revision(fx), at)
	held, held_ok := wj_receipt(fx)
	testing.expect(t, held_ok && held.revision == at)
	testing.expect(t, !window_journal_stopped(&fx.j))
	testing.expect_value(t, window_journal_append(&fx.j, c.record), Adv.Committed)
	cache := window_journal_head_cache(&fx.j)
	item := rs.window_cache_item(cache, 0)
	testing.expect(t, cache != nil && string(item) == "a")
	testing.expect(t, rs.window_cache_verify(fx.s.head, cache))
}

// The exact receipt bytes on disk.
@(private = "file")
wj_receipt_bytes :: proc(fx: ^Wj_Fix) -> (buf: [RECEIPT_BYTES]u8, ok: bool) {
	n, reason := read_private_file(fx.s.host_fd, "receipt", buf[:], RECEIPT_BYTES, fx.s.device)
	return buf, reason == .None && n == RECEIPT_BYTES
}

@(private = "file")
wj_put_receipt :: proc(t: ^testing.T, fx: ^Wj_Fix, bytes: []u8) -> bool {
	removed := posix.unlinkat(posix.FD(fx.s.host_fd), "receipt", {})
	return testing.expect_value(t, removed, posix.result.OK) &&
		testing.expect_value(t, write_immutable(fx.s.host_fd, "receipt", bytes, fx.s.device), st.Reason.None)
}

// Flips one byte of the first journal frame in place. Size and inode stay.
@(private = "file")
wj_damage_journal :: proc(t: ^testing.T, fx: ^Wj_Fix) -> bool {
	idname := id_hex(WJ_RUN)
	dname: [17]u8
	copy(dname[:16], idname[:])
	dir := posix.openat(posix.FD(fx.s.root_fd), cstring(&dname[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return false}
	defer posix.close(dir)
	fd := posix.openat(dir, "journal", {.RDWR, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return false}
	defer posix.close(fd)
	at := posix.off_t(st.HEADER_BYTES + 16)
	one: [1]u8
	if !testing.expect(t, posix.lseek(fd, at, .SET) == at && posix.read(fd, &one[0], 1) == 1) {return false}
	one[0] ~= 1
	return testing.expect(t, posix.lseek(fd, at, .SET) == at && posix.write(fd, &one[0], 1) == 1)
}

// A receipt still naming the replaced stamp is proven by one head inspection.
// The inspection carries that stamp as its checkpoint, so a claim the journal
// does not hold, or an image damaged in place, publishes nothing.
@(private = "file")
wj_predecessor_cases :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b","c"`, 2, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	s := fx.s

	older, older_ok := wj_receipt_bytes(fx)
	before := s.receipt_inspects
	_, ok := wj_reserve(t, fx)
	if !ok || !testing.expect(t, older_ok) {return}
	testing.expect_value(t, s.receipt_inspects - before, u64(1))

	prev := s.stamp
	prev_bytes, prev_ok := wj_receipt_bytes(fx)
	before = s.receipt_inspects
	appended := s.receipt_successor_inspects
	_, ok = wj_reserve(t, fx)
	if !ok || !testing.expect(t, prev_ok) {return}
	testing.expect_value(t, s.receipt_inspects - before, u64(1))
	testing.expect_value(t, s.receipt_successor_inspects - appended, u64(1))

	// Exact current bytes need no query at all.
	before = s.receipt_inspects
	testing.expect_value(t, publish_receipt(s, prev), st.Reason.None)
	testing.expect_value(t, s.receipt_inspects - before, u64(0))

	// Without a live predecessor the same prefix takes both queries.
	if !wj_put_receipt(t, fx, prev_bytes[:]) {return}
	before = s.receipt_inspects
	appended = s.receipt_successor_inspects
	testing.expect_value(t, publish_receipt(s), st.Reason.None)
	testing.expect_value(t, s.receipt_inspects - before, u64(2))

	// A prefix two records old is not the predecessor. It takes the full path.
	if !wj_put_receipt(t, fx, older[:]) {return}
	before = s.receipt_inspects
	testing.expect_value(t, publish_receipt(s, prev), st.Reason.None)
	testing.expect_value(t, s.receipt_inspects - before, u64(2))
	// Neither the unclaimed nor the older receipt takes the successor path.
	testing.expect_value(t, s.receipt_successor_inspects - appended, u64(0))

	// A forged chain under a matching claimed predecessor reaches the final
	// inspection, which refuses the checkpoint and keeps the bytes.
	data, decoded := decode_receipt(prev_bytes[:])
	if !testing.expect(t, decoded) {return}
	data.chain[0] ~= 1
	forged, encoded := encode_receipt(data)
	if !testing.expect(t, encoded) || !wj_put_receipt(t, fx, forged[:]) {return}
	claimed := prev
	claimed.digest = data.chain
	testing.expect_value(t, publish_receipt(s, claimed), st.Reason.Policy)
	kept, kept_ok := wj_receipt_bytes(fx)
	testing.expect(t, kept_ok && kept == forged)
	// The same forgery against the true predecessor is refused by ancestry.
	testing.expect_value(t, publish_receipt(s, prev), st.Reason.Policy)

	// Damage of an old frame that keeps size and inode is found before the swap.
	if !wj_put_receipt(t, fx, prev_bytes[:]) || !wj_damage_journal(t, fx) {return}
	testing.expect_value(t, publish_receipt(s, prev), st.Reason.Policy)
	kept, kept_ok = wj_receipt_bytes(fx)
	testing.expect(t, kept_ok && kept == prev_bytes)
}

@(test)
window_journal_receipt_predecessor_claim_is_exact :: proc(t: ^testing.T) {
	head := st.Stamp{revision = 9, digest = {0 = 2}}
	prev := st.Stamp{revision = 8, digest = {0 = 1}}
	testing.expect(t, receipt_is_predecessor(8, prev.digest, prev, head))
	testing.expect(t, !receipt_is_predecessor(8, head.digest, prev, head), "another chain value")
	testing.expect(t, !receipt_is_predecessor(7, prev.digest, prev, head), "a stale prefix")
	older := st.Stamp{revision = 7, digest = prev.digest}
	testing.expect(t, !receipt_is_predecessor(7, older.digest, older, head), "not the direct predecessor")
	testing.expect(t, !receipt_is_predecessor(8, prev.digest, {}, head), "no live append")
	other := prev
	other.identity.run_id = 1
	testing.expect(t, !receipt_is_predecessor(8, prev.digest, other, head), "another identity")
}

@(test)
window_journal_receipt_error_stops_then_reopen_and_repair_continue :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a"`, 1, false)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	// An obstruction at the receipt name makes the receipt publication fail.
	host := fx.s.host_fd
	testing.expect_value(t, posix.unlinkat(posix.FD(host), "receipt", {}), posix.result.OK)
	testing.expect_value(t, posix.mkdirat(posix.FD(host), "receipt", transmute(posix.mode_t)u16(0o700)), posix.result.OK)
	before := fx.s.head.revision
	testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Error)
	testing.expect(t, window_journal_stopped(&fx.j))
	// The record is committed. The driver does not drive any further.
	testing.expect_value(t, wj_store_revision(fx), before + 1)
	testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Error)
	testing.expect_value(t, wj_store_revision(fx), before + 1)
	_, _, in_ok := window_journal_input(&fx.j, rs.active_view(fx.s.head)[0].key)
	testing.expect(t, !in_ok)
	testing.expect(t, !window_journal_owner_ok(&fx.j))

	// Remove the obstruction, reopen through validation and repair, then recover.
	if !wj_session(t, fx, false) {return}
	testing.expect_value(t, posix.unlinkat(posix.FD(fx.s.host_fd), "receipt", {.REMOVEDIR}), posix.result.OK)
	testing.expect(t, window_journal_reopen(&fx.j))
	testing.expect(t, !window_journal_stopped(&fx.j))
	testing.expect(t, window_journal_repair_receipt(&fx.j))
	rc, rok := wj_receipt(fx)
	testing.expect(t, rok && rc.revision == before + 1)
	fx.now += 1
	testing.expect_value(t, window_journal_recover(&fx.j, rs.Sample{now_ms = fx.now}, false), Adv.Committed)
	rc, rok = wj_receipt(fx)
	testing.expect(t, rok && rc.revision == fx.s.head.revision)

	wj_predecessor_cases(t)
}

@(test)
window_journal_agent_bytes_are_staged_read_back_and_revalidated :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b"`, 1, true)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	payload := transmute([]u8)string("alpha")
	key, ok := wj_step(t, fx, payload)
	if !ok {return}
	cache := window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && string(rs.window_cache_item(cache, 0)) == "alpha")
	ref := fx.s.head.receipts[key.ticket.serial - 1].output
	testing.expect(t, ref == ref_of(payload))
	name := result_name(key, ref)

	// The staged blob reads back through the reader with exact size and hash.
	back: [16]u8
	n, reason := window_journal_read_result(&fx.j, key, ref, back[:])
	testing.expect(t, reason == .None && n == 5 && string(back[:n]) == "alpha")
	n, reason = window_journal_read_result(&fx.j, key, ref, back[:2])
	testing.expect(t, reason != .None && n == 0, "a short destination is refused")

	// An orphan blob for the next key confers nothing. The head stays as it is.
	orphan_key := key
	orphan_key.ticket.item += 1
	orphan_key.ticket.serial += 1
	orphan_ref := ref_of(transmute([]u8)string("omega"))
	testing.expect_value(t, stage_result(&fx.s.result_ctx, orphan_key, orphan_ref, transmute([]u8)string("omega")), st.Reason.None)
	revision := fx.s.head.revision
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	testing.expect_value(t, fx.s.head.revision, revision)
	testing.expect(t, window_journal_head_cache(&fx.j).cursor.window.done == 1)

	// A swapped blob of the same size fails the reopen and exposes nothing.
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), transmute([]u8)string("omega")), st.Reason.None)
	if !wj_session(t, fx, false) {return}
	testing.expect(t, !window_journal_reopen(&fx.j))
	testing.expect(t, fx.s.head == nil)
	testing.expect(t, rs.window_cache_item(&fx.j.caches[0], 0) == nil && rs.window_cache_item(&fx.j.caches[1], 0) == nil)
	// A longer blob fails the exact size and EOF check.
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), transmute([]u8)string("alpha!")), st.Reason.None)
	if !wj_session(t, fx, false) {return}
	testing.expect(t, !window_journal_reopen(&fx.j))
	// A missing blob fails closed.
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), nil, true), st.Reason.None)
	if !wj_session(t, fx, false) {return}
	testing.expect(t, !window_journal_reopen(&fx.j))
	// The exact bytes restore the run. Cache and slots come back verified.
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), payload), st.Reason.None)
	if !wj_session(t, fx, false) {return}
	testing.expect(t, window_journal_reopen(&fx.j))
	cache = window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && string(rs.window_cache_item(cache, 0)) == "alpha" && rs.window_cache_verify(fx.s.head, cache))
	testing.expect_value(t, fx.s.head.revision, revision)
}

@(private = "file")
WJ_I8 :: `"a","b","c","d","e","f","g","h"`
@(private = "file")
WJ_I9 :: `"a","b","c","d","e","f","g","h","i"`
@(private = "file")
WJ_I10 :: `"a","b","c","d","e","f","g","h","i","j"`

// 4096 control bytes escape to six bytes each, so eight such replies fill the
// compact array to exactly 196633 bytes.
@(private = "file")
wj_big :: proc() -> []u8 {
	b, _ := make([]u8, fr.MAX_TEXT_BYTES)
	for &x in b {x = 1}
	return b
}

@(private = "file")
wj_fill :: proc(t: ^testing.T, fx: ^Wj_Fix, big: []u8, n: int) -> bool {
	for _ in 0 ..< n {
		if _, ok := wj_step(t, fx, big); !ok {return false}
	}
	return true
}

// Everything a reopen has to reproduce from the committed prefix alone.
@(private = "file")
Wj_Snap :: struct {
	revision: u64,
	digest:   st.Digest,
	terminal: rs.Terminal,
	used:     u32,
	cursor:   rs.Window_Cursor,
	receipts: [16]rs.Receipt,
}

@(private = "file")
wj_snap :: proc(fx: ^Wj_Fix) -> (snap: Wj_Snap) {
	h := fx.s.head
	snap.revision, snap.digest, snap.terminal, snap.used = h.revision, fx.s.stamp.digest, h.terminal, h.scheduler.used
	if c := window_journal_head_cache(&fx.j); c != nil {snap.cursor = c.cursor}
	for i in 0 ..< min(int(snap.used), len(snap.receipts)) {snap.receipts[i] = h.receipts[i]}
	return
}

// Fresh session, real reopen, same facts and no reissue after the terminal.
@(private = "file")
wj_reopen_same :: proc(t: ^testing.T, fx: ^Wj_Fix, before: Wj_Snap) -> bool {
	if !wj_session(t, fx, false) {return false}
	if !testing.expect(t, window_journal_reopen(&fx.j) && fx.s.head != nil) {return false}
	if !testing.expect(t, wj_snap(fx) == before, "reopen reproduces revision, digest, terminal, cursor and receipts") {return false}
	rev := wj_store_revision(fx)
	if !testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Frozen) {return false}
	return testing.expect_value(t, wj_store_revision(fx), rev)
}

@(test)
window_journal_overflow_exact_boundary_succeeds_and_one_more_reply_fails_durably :: proc(t: ^testing.T) {
	big := wj_big()
	defer delete(big)

	// Exactly 196633 bytes still join. Publication and reopen agree.
	fx := wj_make(t, WJ_I8, 1, true)
	if fx == nil {return}
	if wj_source(t, fx) && wj_fill(t, fx, big, 8) {
		if _, ok := wj_step(t, fx); ok {
			h := fx.s.head
			testing.expect_value(t, h.terminal.cause, rs.Cause.Succeeded)
			testing.expect_value(t, h.terminal.sink.size, u32(fr.MAX_JOINED_BYTES))
			testing.expect_value(t, h.input.size, u32(196633))
			testing.expect(t, h.text[0] == '[' && h.text[196632] == ']' && ref_of(h.text[:196633]) == h.terminal.sink, "ordered sink bytes")
			wj_reopen_same(t, fx, wj_snap(fx))
		}
	}
	wj_free(fx)

	// One more nonempty reply fails the wave whole. The ninth is evidence only.
	fx = wj_make(t, WJ_I9, 1, true)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) || !wj_fill(t, fx, big, 8) {return}
	key, ok := wj_reserve(t, fx)
	if !ok || !wj_dispatch(t, fx, key) {return}
	nine := transmute([]u8)string("omega")
	ref := ref_of(nine)
	if !wj_complete(t, fx, key, nine) {return}
	h := fx.s.head
	testing.expect_value(t, h.terminal.cause, rs.Cause.Failed)
	testing.expect(t, h.terminal.sink == (rs.Ref{}) && h.input == (rs.Ref{}), "no partial sink")
	testing.expect(t, h.terminal.decisive == key && h.terminal.uncertain_count == 0 && h.terminal.used == 10)
	testing.expect_value(t, h.scheduler.used, u32(10))
	testing.expect_value(t, len(rs.active_view(h)), 0)
	r := h.receipts[key.ticket.serial - 1]
	testing.expect(t, r.disposition == .Failure && r.failure == .Failed && r.output == ref, "decisive failure keeps the input evidence")
	cache := window_journal_head_cache(&fx.j)
	testing.expect(t, cache != nil && cache.cursor.window.stop == .Limit && cache.cursor.window.done == 8 && !cache.cursor.window.joined)
	testing.expect(t, cache != nil && rs.window_cache_verify(h, cache))
	testing.expect_value(t, wj_store_revision(fx), h.revision)
	rc, rok := wj_receipt(fx)
	testing.expect(t, rok && rc.revision == h.revision, "confirmed receipt is published")
	back: [16]u8
	n, reason := window_journal_read_result(&fx.j, key, ref, back[:])
	testing.expect(t, reason == .None && n == 5 && string(back[:n]) == "omega")
	// No success, late completion or reissue after the terminal.
	rev := h.revision
	testing.expect_value(t, wj_adv(fx, {event = {op = .Reserve}}), Adv.Frozen)
	testing.expect_value(t, wj_adv(fx, {event = {op = .Complete, key = key, outcome = .Success}, payload = nine}), Adv.Frozen)
	testing.expect_value(t, wj_store_revision(fx), rev)
	before := wj_snap(fx)
	if !wj_reopen_same(t, fx, before) {return}

	// The decisive blob is authority. Remove, replace, truncate or extend it.
	name := result_name(key, ref)
	bad := [?][]u8{nil, transmute([]u8)string("alpha"), transmute([]u8)string("omeg"), transmute([]u8)string("omega!")}
	for blob, i in bad {
		testing.expect_value(t, wj_swap_blob(fx, string(name[:]), blob, i == 0), st.Reason.None)
		if !wj_session(t, fx, false) {return}
		testing.expectf(t, !window_journal_reopen(&fx.j) && fx.s.head == nil, "blob variant %d", i)
		testing.expect(t, rs.window_cache_item(&fx.j.caches[0], 0) == nil && rs.window_cache_item(&fx.j.caches[1], 0) == nil)
	}
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), nine), st.Reason.None)
	wj_reopen_same(t, fx, before)
}

// Source, eight full replies, then the ninth and tenth reserved. Variant 0 and 3
// dispatch the earlier key, 1 only the later one, 2 and 3 both.
@(private = "file")
wj_two_live :: proc(t: ^testing.T, fx: ^Wj_Fix, big: []u8, variant: int) -> (k8, k9: rs.Key, ok: bool) {
	if !wj_source(t, fx) || !wj_fill(t, fx, big, 8) {return {}, {}, false}
	k8, ok = wj_reserve(t, fx)
	if !ok {return {}, {}, false}
	k9, ok = wj_reserve(t, fx)
	if !ok || k8 == k9 {return {}, {}, false}
	switch variant {
	case 0: ok = wj_dispatch(t, fx, k8)
	case 1: ok = wj_dispatch(t, fx, k9)
	case: ok = wj_dispatch(t, fx, k8) && wj_dispatch(t, fx, k9)
	}
	return k8, k9, ok
}

@(test)
window_journal_overflow_with_a_live_sibling_closes_it_and_reopens :: proc(t: ^testing.T) {
	big := wj_big()
	defer delete(big)
	omega := transmute([]u8)string("omega")
	ref := ref_of(omega)
	for variant in 0 ..< 4 {
		fx := wj_make(t, WJ_I10, 2, true)
		if fx == nil {return}
		k8, k9, ok := wj_two_live(t, fx, big, variant)
		if ok {
			// Variant 1 and 2 complete the later serial, 0 and 3 the earlier.
			dec, sib := k9, k8
			if variant == 0 || variant == 3 {dec, sib = k8, k9}
			if wj_complete(t, fx, dec, omega) {
				h := fx.s.head
				testing.expect_value(t, h.terminal.cause, rs.Cause.Failed)
				testing.expect(t, h.terminal.decisive == dec && h.terminal.sink == (rs.Ref{}) && h.input == (rs.Ref{}))
				testing.expect_value(t, h.scheduler.used, u32(11))
				testing.expect_value(t, len(rs.active_view(h)), 0)
				d := h.receipts[dec.ticket.serial - 1]
				testing.expect(t, d.disposition == .Failure && d.failure == .Failed && d.output == ref, "decisive evidence")
				s := h.receipts[sib.ticket.serial - 1]
				// Only a dispatched sibling can have started, so it is uncertain.
				want := rs.Disposition.Uncertain if variant >= 2 else rs.Disposition.Unlaunched
				testing.expectf(t, s.disposition == want && s.output == (rs.Ref{}) && s.failure == .None, "variant %d sibling", variant)
				if want == .Uncertain {
					testing.expect(t, h.terminal.uncertain_count == 1 && h.terminal.uncertain[0] == sib)
				} else {
					testing.expect_value(t, h.terminal.uncertain_count, u32(0))
				}
				cache := window_journal_head_cache(&fx.j)
				testing.expect(t, cache != nil && cache.cursor.window.stop == .Limit && cache.cursor.window.done == 8 && rs.window_cache_verify(h, cache))
				testing.expect_value(t, wj_store_revision(fx), h.revision)
				wj_reopen_same(t, fx, wj_snap(fx))
			}
		}
		wj_free(fx)
	}
}

@(test)
window_journal_overflow_cancellation_after_staging_wins_and_orphan_evidence_is_inert :: proc(t: ^testing.T) {
	big := wj_big()
	defer delete(big)
	omega := transmute([]u8)string("omega")
	ref := ref_of(omega)
	fx := wj_make(t, WJ_I10, 2, true)
	if fx == nil {return}
	defer wj_free(fx)
	k8, k9, ok := wj_two_live(t, fx, big, 2)
	if !ok {return}
	fx.cancel_sync = true
	if !wj_complete(t, fx, k8, omega) {return}
	fx.cancel_sync = false
	h := fx.s.head
	testing.expect_value(t, h.terminal.cause, rs.Cause.Cancelled)
	testing.expect(t, h.terminal.sink == (rs.Ref{}) && h.terminal.uncertain_count == 2, "both dispatched attempts are uncertain")
	testing.expect_value(t, h.scheduler.used, u32(11))
	for k in ([2]rs.Key{k8, k9}) {
		r := h.receipts[k.ticket.serial - 1]
		testing.expect(t, r.disposition == .Uncertain && r.output == (rs.Ref{}), "the stop wins, the reply is not consumed")
	}
	testing.expect_value(t, wj_store_revision(fx), h.revision)
	back: [16]u8
	n, reason := window_journal_read_result(&fx.j, k8, ref, back[:])
	testing.expect(t, reason == .None && n == 5, "the staged blob stays as an orphan")
	before := wj_snap(fx)
	if !wj_reopen_same(t, fx, before) {return}
	// Reopen does not consume the orphan. Without it the run still reopens.
	name := result_name(k8, ref)
	testing.expect_value(t, wj_swap_blob(fx, string(name[:]), nil, true), st.Reason.None)
	wj_reopen_same(t, fx, before)
}

@(test)
window_journal_overflow_forged_against_a_fitting_prefix_is_refused :: proc(t: ^testing.T) {
	fx := wj_make(t, `"a","b","c"`, 1, true)
	if fx == nil {return}
	defer wj_free(fx)
	if !wj_source(t, fx) {return}
	key, ok := wj_reserve(t, fx)
	if !ok || !wj_dispatch(t, fx, key) {return}
	alpha := transmute([]u8)string("alpha")
	ref := ref_of(alpha)
	cmd := rs.Command{event = {op = .Complete, key = key, outcome = .Success}, payload = alpha}
	d := window_journal_prepare(&fx.j, rs.Sample{now_ms = fx.now + 1}, cmd)
	if !testing.expect_value(t, d.status, rs.Status.Prepared) {return}
	forged := d.record
	forged.closed[0].disposition, forged.closed[0].failure = .Failure, .Failed
	forged.terminal = rs.Terminal{
		identity = forged.identity, revision = forged.revision, cause = .Failed, decisive = key,
		used = fx.s.head.scheduler.used, highest_attempt = fx.s.head.highest_attempt,
	}
	// Matching valid bytes and ref are durable, but the settlement fits.
	testing.expect_value(t, stage_result(&fx.s.result_ctx, key, ref, alpha), st.Reason.None)
	rev := fx.s.head.revision
	testing.expect_value(t, window_journal_append(&fx.j, forged), Adv.Error)
	testing.expect_value(t, fx.s.head.revision, rev)
	testing.expect_value(t, wj_store_revision(fx), rev)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.None)
	// The honest reply is still accepted afterwards.
	testing.expect_value(t, wj_adv(fx, cmd), Adv.Committed)
	testing.expect_value(t, fx.s.head.terminal.cause, rs.Cause.None)
	testing.expect(t, window_journal_head_cache(&fx.j).cursor.window.done == 1)
}

// Replaces one result blob by exact bytes, or removes it first when present.
@(private = "file")
wj_swap_blob :: proc(fx: ^Wj_Fix, name: string, bytes: []u8, remove_only := false) -> st.Reason {
	if fx.s == nil || fx.s.host_fd < 0 {return .Invalid}
	buf: [80]u8
	if len(name) >= len(buf) {return .Invalid}
	copy(buf[:], name)
	posix.unlinkat(posix.FD(fx.s.host_fd), cstring(raw_data(buf[:])), {})
	if remove_only {return .None}
	return write_immutable(fx.s.host_fd, name, bytes, fx.s.device)
}

@(private = "file")
Wj_Fail :: struct {
	count, fail_at, live: int,
}

@(private = "file")
wj_fail_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> (
	[]byte, mem.Allocator_Error,
) {
	fa := (^Wj_Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
		fa.live += 1
	case .Free:
		if old_memory != nil {
			fa.live -= 1
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
window_journal_init_validates_and_frees_on_every_allocation_failure :: proc(t: ^testing.T) {
	fx := new(Wj_Fix)
	defer wj_free(fx)
	doc, derr := strings.concatenate([]string{WJ_A, WJ_PASS, WJ_B, `"a"`, `],"concurrency":1,"window":true}}}]}`})
	if derr != nil {return}
	fx.src = doc
	pin, code := window_pin_open(transmute([]u8)fx.src, false, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	fx.pin, fx.pinned = pin, true
	view, vok := local.window_owner_view(&fx.pin.owner)
	if !testing.expect(t, vok) {return}
	s := new(Session)
	defer free(s)
	s.ws_a, s.ws_b = new(rs.Workspace), new(rs.Workspace)
	defer free(s.ws_a)
	defer free(s.ws_b)
	s.identity = {run_id = WJ_RUN}
	s.header = rs.Header{identity = s.identity}
	jv := Window_Journal{}
	testing.expect(t, !window_journal_init(nil, s, view, context.allocator))
	testing.expect(t, !window_journal_init(&jv, nil, view, context.allocator))
	testing.expect(t, !window_journal_init(&jv, s, fr.Window_View{}, context.allocator))
	bad := s^
	bad.identity.run_id = 0
	testing.expect(t, !window_journal_init(&jv, &bad, view, context.allocator))
	bad = s^
	bad.header.identity.policy[0] = 1
	testing.expect(t, !window_journal_init(&jv, &bad, view, context.allocator))
	bad = s^
	bad.ws_b = bad.ws_a
	testing.expect(t, !window_journal_init(&jv, &bad, view, context.allocator))
	testing.expect(t, window_journal_stopped(&jv))
	for at in 1 ..= 4 {
		fa := Wj_Fail{fail_at = at}
		a := mem.Allocator{procedure = wj_fail_proc, data = &fa}
		j: Window_Journal
		ok := window_journal_init(&j, s, view, a)
		testing.expectf(t, ok == (at == 4), "init at allocation %d", at)
		if ok {
			testing.expect(t, !window_journal_stopped(&j))
			testing.expect(t, window_journal_head_cache(&j) == nil, "no head before create")
			window_journal_release(&j)
			window_journal_release(&j)
		}
		testing.expectf(t, fa.live == 0, "live allocations after %d", at)
	}
	s.binding = {}
}
