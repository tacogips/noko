#+build darwin
#+test
package runhost

import "core:mem"
import ad "../adapter"
import "core:os"
import "core:sys/posix"
import local "../flowplan/local"
import "core:testing"
import fp "../flowplan"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import wp "../../tests/watchproof/witness"

@(private = "file")
WP_BOOT :: [16]u8{0 = 9}

@(private = "file")
WP_PROMPT :: "continue the offline fixture"

@(private)
Watchproof_Fixture :: struct {
	s: ^Session,
	out: Report,
	plan: wp.Plan,
	journal: Window_Journal,
	pin: Window_Pin,
	source: [2048]u8,
	now: u64,
	cancel, lost: bool,
	budget: rp.Watch_Budget_Result,
	engine, usage: rc.Result,
	scheduler: rs.Status,
	suffix_reason: st.Reason,
	issue_denied: bool,
	reopens: u32,
	count, width: u32,
	lane: string,
	status, reason: string,
	history: [fr.MAX_BUDGET][rc.MAX_ATTEMPTS]rs.Key,
	retired_images: [fr.MAX_BUDGET]rs.Ref,
	retired_revisions: [fr.MAX_BUDGET]u64,
	keys: [fr.MAX_BUDGET]rs.Key,
	generations: [fr.MAX_BUDGET]u32,
}

@(private = "file")
wp_now :: proc(ctx: rawptr) -> (u64, bool) {
	f := (^Watchproof_Fixture)(ctx)
	return f.now, !f.lost
}

@(private = "file")
wp_boot :: proc(_: rawptr) -> ([16]u8, bool) {return WP_BOOT, true}

@(private = "file")
wp_cancel :: proc(ctx: rawptr) -> bool {return (^Watchproof_Fixture)(ctx).cancel}

// The fixture owns the two session workspaces and the checked plan. No
// provider, worker or grant is installed. Scalar proposals use only the
// same internal append seam as the offline window journal tests.
@(private)
wp_open :: proc(t: ^testing.T, f: ^Watchproof_Fixture, root: string, count, width, limit: u32, window: bool) -> bool {
	a := context.allocator
	source, shaped := wp.plan_source(f.source[:], count, width, window)
	if !testing.expect(t, shaped) {return false}
	if window {
		pin, code := window_pin_open_in_mode(source, true, a, true)
		if !testing.expect_value(t, code, fr.Code.None) {return false}
		f.pin = pin
		view, valid := local.window_owner_view(&f.pin.owner)
		if !testing.expect(t, valid) {return false}
		f.plan.view, f.plan.plan = view, view.plan
	} else if !testing.expect(t, wp.open_normal_plan(&f.plan, source, a)) {return false}
	s, err := new(Session, a)
	if !testing.expect(t, err == nil) {return false}
	f.s = s
	s.a, s.out, s.root_fd, s.host_fd, s.lock_fd = a, &f.out, -1, -1, -1
	s.platform = {ctx = f, now_ms = wp_now, boot_uuid = wp_boot, signalled = wp_cancel}
	s.req = {op = .Run, verb = "run", root = root, run_id = 7}
	s.source = source
	f.count, f.width = count, width
	s.ws_a, err = new(rs.Workspace, a)
	if !testing.expect(t, err == nil) {return false}
	s.ws_b, err = new(rs.Workspace, a)
	if !testing.expect(t, err == nil) {return false}
	s.input_copy, err = make([]u8, fr.MAX_JOINED_BYTES, a)
	if !testing.expect(t, err == nil && watch_allocate(s)) {return false}
	dir, device, inode, walked := walk_root(root)
	if !testing.expect_value(t, walked, st.Reason.None) {return false}
	s.root_fd, s.device, s.inode = dir, device, inode

	policy := rc.Policy{
		enabled = true, check_ms = 1000, stall_ms = 2000, grace_ms = 2000,
		strategy = .Nudge, max_nudges = 1, max_replacements = 1, final_limit = fr.MAX_TEXT_BYTES,
	}
	typed := &f.pin.plan if window else &f.plan.typed
	sum, known := fp.summary(typed)
	if !testing.expect(t, known) {return false}
	mode := rs.Watch_Mode.Window if window else rs.Watch_Mode.Normal
	pin_hash: st.Digest
	if window {pin_hash = watch_window_commitment(&f.pin)}
	h := rs.Header{
		identity = {run_id = s.req.run_id, definition = sha256(source)},
		limit = limit, deadline_ms = 20_000,
		stall_ms = policy.stall_ms, monitored = true, watch = mode,
	}
	manifest := st.Watch_Manifest{
		mode = mode, route = .Codex, strategy = .Nudge,
		run_id = h.identity.run_id, start_ms = h.start_ms, deadline_ms = h.deadline_ms,
		root_limit = limit, revision_limit = rs.MAX_REVISION, compiler = sum.revision,
		instance = sum.instance, source = h.identity.definition, window_pin = pin_hash,
		grant = sha256(transmute([]u8)string("offline watchproof fixture")),
		policy = rc.policy_digest(policy), check_ms = policy.check_ms, stall_ms = policy.stall_ms,
		grace_ms = policy.grace_ms, final_limit = policy.final_limit,
		max_nudges = policy.max_nudges, max_replacements = policy.max_replacements,
		prompt = ref_of(transmute([]u8)string(WP_PROMPT)),
	}
	bytes, anchor, encoded := st.watch_manifest_encode(manifest)
	h.identity.policy = watch_binding_policy(h, WP_BOOT, anchor)
	binding, sealed := build_watch_binding(h, WP_BOOT, anchor)
	if !testing.expect(t, encoded && sealed) {return false}
	s.identity = h.identity
	if status := acquire_owner(s); !testing.expect_value(t, status.reason, st.Reason.None) {return false}
	id := id_hex(s.req.run_id)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], id[:])
	host, made := make_host_dir(s.root_fd, string(name[:]))
	if !testing.expect_value(t, made, st.Reason.None) {return false}
	s.host_fd = host
	s.watch.input = {header = h, manifest = manifest, policy = policy}
	copy(s.watch.input.text[:], WP_PROMPT)
	watch_set_binding(s, WP_BOOT, binding, anchor, f.plan.plan)
	if !window {s.plan = f.plan.plan}
	if window {
		if !testing.expect(t, window_journal_init(&f.journal, s, f.plan.view, a)) {return false}
		s.watch.window = &f.journal
	}
	if !testing.expect_value(t, watch_stage_input(s.host_fd, device, binding[:], bytes[:], WP_PROMPT), st.Reason.None) ||
	   !testing.expect_value(t, write_immutable(s.host_fd, "source", source, device), st.Reason.None) ||
	   !testing.expect_value(t, write_immutable(s.host_fd, "binding", binding[:], device), st.Reason.None) {return false}
	result, stamp := st.create_watch(&s.owner, s.token, h, s.binding, s.ws_a)
	if !testing.expect_value(t, result.status.reason, st.Reason.None) {return false}
	s.head, s.scratch, s.stamp = s.ws_a, s.ws_b, stamp
	return testing.expect_value(t, publish_receipt(s), st.Reason.None)
}

@(private)
wp_close :: proc(t: ^testing.T, f: ^Watchproof_Fixture) {
	window_journal_release(&f.journal)
	if f.s != nil {
		if f.s.watch != nil {
			f.s.watch.window = nil
			watch_release(f.s)
		}
		f.s.plan = nil // borrowed from the fixture owner
		testing.expect(t, cleanup_session(f.s), "watchproof session cleanup")
	}
	wp.close_plan(&f.plan)
	window_pin_release(&f.pin)
	mem.zero_explicit(f, size_of(Watchproof_Fixture))
	free(f)
}

@(private)
wp_advance :: proc(f: ^Watchproof_Fixture, command: rs.Command, proposal: Watch_Proposal = {}) -> Adv {
	s := f.s
	sample, lost := current_sample(s)
	use, cmd := sample, command
	if lost {
		use, cmd = pin_clock_sample(sample, s.head.last_ms), {event = {op = .Stop, reason = .Clock_Lost}}
	}
	decision := watch_scheduler_prepare(s, use, cmd)
	f.scheduler = decision.status
	f.issue_denied = false
	if decision.status == .Prepared && decision.record.event.op == .Reserve && decision.record.issued_count != 0 {
		_, budget := rp.watch_debit(s.watch.current.budget, .Issue, decision.record.issued_count)
		f.issue_denied = budget == .Root_Limit
	}
	adv := watch_advance(s, sample, command, lost, proposal)
	if adv == .Committed {
		// Every selected accounting image is immutable. Keep the reference for
		// historical Usage after the host has retired the corresponding line.
		delta := s.watch.current.reader.last
		for change in delta.changes[:delta.count] {
			serial := change.key.ticket.serial
			if serial == 0 || serial > len(f.keys) {return .Error}
			if change.accounting != {} {
				f.retired_images[serial - 1] = change.after
				f.retired_revisions[serial - 1] = s.head.revision - 1
			}
		}
		if !wp_refresh_keys(f) {return .Error}
	}
	return adv
}

@(private)
wp_refresh_keys :: proc(f: ^Watchproof_Fixture) -> bool {
	for entry in rs.active_view(f.s.head) {
		serial := entry.key.ticket.serial
		if serial < 1 || serial > len(f.keys) {return false}
		i := serial - 1
		if f.keys[i] == entry.key {continue}
		generation := f.generations[i]
		if generation >= len(f.history[i]) {return false}
		f.history[i][generation] = entry.key
		f.keys[i], f.generations[i] = entry.key, generation + 1
	}
	return true
}

@(private)
wp_key :: proc(f: ^Watchproof_Fixture, key: wp.Key) -> rs.Key {
	if key.serial == 0 || key.serial > len(f.keys) {return {}}
	if key.attempt == 0 || key.attempt > f.generations[key.serial - 1] {return {}}
	native := f.history[key.serial - 1][key.attempt - 1]
	return native if wp_model_key(f, native) == key else rs.Key{}
}

@(private = "file")
wp_proposal :: proc(f: ^Watchproof_Fixture, line: ^Watch_Lineage, req: rc.Request) -> Watch_Proposal {
	s := f.s
	p := Watch_Proposal{input = {sample = {now_ms = f.now}, route = s.watch.current.route, request = req}}
	p.input.session.state = line.session
	if line.session == .Live_Conversational {p.input.session.bound = line.epoch}
	return p
}

@(private)
wp_claim :: proc(f: ^Watchproof_Fixture, key: rs.Key) -> Adv {
	s := f.s
	line := watch_line(s.watch.current, key.ticket)
	if line == nil {return .Error}
	_, text, ok := watch_input(s, key)
	if !ok {return .Error}
	parent: st.Digest
	if line.engine.next == .Handover {
		text, ok = watch_handover(s, line.engine.attempts[line.engine.attempt_n - 1], text, line.engine.allowance_used + 1)
		if !ok {return .Error}
		parent = line.assembly
	}
	req := rc.Request{id = line.engine.revision + 1, op = .Claim, key = key,
	                  input_rev = input_revision(text), final_bytes = u64(len(text))}
	req.auth = watch_auth(s.watch.current.route, s.head.revision, s.header.limit, req, key, req.input_rev)
	p := wp_proposal(f, line, req)
	p.input.parent_input, p.input.assembly = parent, ref_of(transmute([]u8)text)
	f.engine = rc.replay_watch_input(&line.engine, &s.watch.current.next, s.head, p.input)
	return wp_advance(f, {event = {op = .Dispatch, key = key}}, p)
}

@(private)
wp_keyed :: proc(f: ^Watchproof_Fixture, key: rs.Key, op: rc.Op, nudge := rc.Nudge_Result.None) -> Adv {
	s := f.s
	line := watch_line(s.watch.current, key.ticket)
	if line == nil {return .Error}
	i := mon_attempt(&line.engine, key)
	if i < 0 {return .Error}
	a := line.engine.attempts[i]
	req := rc.Request{id = line.engine.revision + 1, op = op, key = key, seq = a.last_seq + 1}
	if op == .Nudge_Result {
		req.seq, req.ordinal, req.nudge = 0, line.pending, nudge
	}
	p := wp_proposal(f, line, req)
	if op == .Heartbeat {
		p.input.session = {state = .Live_Conversational, bound = line.epoch}
	}
	f.engine = rc.replay_watch_input(&line.engine, &s.watch.current.next, s.head, p.input)
	return wp_advance(f, {event = {op = .Watch_Meta, key = key}}, p)
}

@(private = "file")
wp_tick :: proc(f: ^Watchproof_Fixture, key: rs.Key) -> Adv {
	s := f.s
	fold := s.watch.current
	line := watch_line(fold, key.ticket)
	if line == nil {return .Error}
	i := mon_attempt(&line.engine, key)
	if i < 0 {return .Error}
	if line.pending != 0 {return .Idle}
	p := wp_proposal(f, line, {id = line.engine.revision + 1, op = .Tick})
	if line.session == .Live_Conversational {
		p.input.request.auth = watch_auth(fold.route, s.head.revision, s.header.limit, p.input.request,
		                                key, line.engine.attempts[i].input_rev)
	}
	result := rc.replay_watch_input(&line.engine, &fold.next, s.head, p.input)
	f.engine = result
	if !result.committed {return .Idle if result.status == .Idle else .Error}
	if result.effect.kind == .Send_Nudge {
		_, budget := rp.watch_debit(fold.budget, .Nudge, 1)
		f.budget = budget
		if budget != .Applied {
			return wp_advance(f, {event = {op = .Stop, reason = .Watch_Budget}})
		}
	}
	return wp_advance(f, {event = {op = .Watch_Meta, key = key}}, p)
}

@(private)
wp_complete :: proc(f: ^Watchproof_Fixture, key: rs.Key, cost: rc.Cost, definite: bool, tamper: string) -> Adv {
	s := f.s
	fold := s.watch.current
	line := watch_line(fold, key.ticket)
	if line == nil {return .Error}
	i := mon_attempt(&line.engine, key)
	if i < 0 {return .Error}
	a := line.engine.attempts[i]
	p := Watch_Proposal{input = {sample = {now_ms = f.now}, route = fold.route, request = {
		id = line.engine.revision + 1, op = .Complete, key = key,
		seq = a.last_seq + 1, outcome = .Success,
	}}}
	f.engine = rc.replay_watch_input(&line.engine, &fold.next, s.head, p.input)
	if !f.engine.committed || f.engine.status != .Applied {return .Error}
	watch_pair_usage(&p, f.engine, cost, .Settle if definite else .Pending)
	if p.usage != {} {
		f.usage = rc.replay_watch_input(&fold.next, &fold.paired, s.head, p.usage)
	}
	switch tamper {
	case "none":
	case "key": p.usage.request.key = f.keys[2] if key == f.keys[1] else f.keys[1]
	case "route": p.usage.route += 1
	case "sample": p.usage.sample.now_ms += 1
	case "session": p.usage.session = {state = .Ended}
	case "teardown": p.usage.teardown = {key = key, joined = true}
	case "id": p.usage.request.id += 1
	case: return .Error
	}
	item := key.ticket.item
	output := [3]u8{'0' + u8(item / 100), '0' + u8(item / 10 % 10), '0' + u8(item % 10)}
	return wp_advance(f, {event = {op = .Complete, key = key, outcome = .Success}, payload = output[:]}, p)
}

// Re-read the selected files with a fresh production fold and, for
// windows, a fresh pair of validator caches. This does not install a cursor.
@(private)
wp_replay :: proc(t: ^testing.T, f: ^Watchproof_Fixture, scan: ^Watchproof_Rows = nil, suffix_verdict := st.Reason.None) -> bool {
	s := f.s
	w := s.watch
	a := s.a
	view, view_err := new(Session, a)
	if !testing.expect(t, view_err == nil) {return false}
	defer free(view, a)
	pair, pair_err := new([2]rs.Workspace, a)
	if !testing.expect(t, pair_err == nil) {return false}
	defer free(pair, a)
	fold, fold_err := new(Watch_Fold, a)
	if !testing.expect(t, fold_err == nil) {return false}
	defer free(fold, a)
	_, anchor, encoded := st.watch_manifest_encode(w.input.manifest)
	if !testing.expect(t, encoded) {return false}
	fold.reader = {dir = s.host_fd, device = s.device, previous = anchor}
	fold.plan, fold.route, fold.policy = s.binding.plan, w.current.route, w.input.policy
	fold.budget = {limit = s.header.limit, replacement_cap = w.input.policy.max_replacements}
	j: Window_Journal
	defer window_journal_release(&j)
	validate: st.Window_Validate
	if w.window != nil {
		view.identity, view.header, view.ws_a, view.ws_b = s.identity, s.header, &pair[0], &pair[1]
		view.result_ctx = s.result_ctx
		if !testing.expect(t, window_journal_init(&j, view, f.plan.view, a)) {return false}
		validate = watch_window_validate
	}
	visit, visit_ctx := st.Watch_Replay_Visit(watch_fold_record), rawptr(fold)
	if scan != nil {
		scan.fold = fold
		visit, visit_ctx = wp_check_row, scan
	}
	head, stamp, status := st.replay_watch(&s.owner, s.token, s.header, s.binding, &pair[0], &pair[1],
		result_reader, &s.result_ctx, visit, visit_ctx, window = validate, window_ctx = &j)
	if !testing.expect_value(t, status.reason, st.Reason.None) || !testing.expect(t, head != nil) {return false}
	if is_terminal(s) {
		selected, suffix := w.current, w.suffix
		live_head, live_stamp := s.head, s.stamp
		w.current, w.suffix = fold, {}
		s.head, s.stamp = head, stamp
		reason := watch_suffix_read(s)
		replayed := w.suffix
		w.current, w.suffix = selected, suffix
		s.head, s.stamp = live_head, live_stamp
		if !testing.expect(t, reason == suffix_verdict && suffix == replayed, "frozen suffix matches selected head") {return false}
	}
	if !testing.expect(t, head^ == s.head^) ||
	   !testing.expect(t, stamp.identity == s.stamp.identity && stamp.revision == s.stamp.revision && stamp.cursor == 0 &&
	                   stamp.digest == s.stamp.digest, "selected identity, revision and chain digest") ||
	   !testing.expect(t, fold.budget == w.current.budget && fold.reader.previous == w.current.reader.previous &&
	                   fold.lines == w.current.lines && fold.retired == w.current.retired &&
	                   fold.attempts == w.current.attempts && fold.receipts == w.current.receipts &&
	                   fold.engine_revision == w.current.engine_revision && fold.collect == w.current.collect,
	                   "selected blobs, lineage and retired accounting") ||
	   !testing.expect_value(t, watch_fold_totals(fold), watch_fold_totals(w.current)) {return false}
	if validate != nil {
		live, reopened := journal_cache(w.window, s.head), journal_cache(&j, head)
		if !testing.expect(t, live != nil && reopened != nil && live.cursor == reopened.cursor &&
		                   live.refs == reopened.refs, "window cursor and result references") {return false}
		for i in 0 ..< live.cursor.window.n {
			if !testing.expect(t, string(rs.window_cache_item(live, i)) == string(rs.window_cache_item(reopened, i))) {
				return false
			}
		}
	}
	return true
}

@(private)
wp_root :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	parent := os.get_env_alloc("NOKO_WATCHPROOF_SCRATCH", context.allocator)
	defer delete(parent)
	suffix :: "/watchproof-XXXXXX"
	if !testing.expect(t, len(parent) > 0 && parent[0] == '/' && len(parent) + len(suffix) < len(buf^),
	                   "set NOKO_WATCHPROOF_SCRATCH to a private canonical directory") {return ""}
	n := copy(buf[:], parent)
	n += copy(buf[n:], suffix)
	if !testing.expect(t, posix.mkdtemp(raw_data(buf[:])) != nil, "create watchproof fixture") {return ""}
	return string(buf[:n])
}

// An offline scalar scenario may deliberately omit a usage input or
// present malformed paired input. All journal and effect checks remain
// in the production fold and scheduler.
@(private)
wp_apply_refill :: proc(f: ^Watchproof_Fixture, a: wp.Action) -> (Adv, bool) {
	if a.op == "Stutter" {return .Idle, true}
	f.now, f.cancel = a.at, a.op == "Cancel"
	key := wp_key(f, a.key)
	switch a.op {
	case "Reserve", "Join": return wp_advance(f, {event = {op = .Reserve}}), true
	case "Dispatch":
		if key == {} {return .Error, false}
		if a.slot >= 0 {return wp_claim(f, key), true}
		return wp_advance(f, {event = {op = .Dispatch, key = key}}), true
	case "Start":
		return wp_keyed(f, key, .Start), key != {}
	case "Heartbeat":
		return wp_keyed(f, key, .Heartbeat), key != {}
	case "Usage":
		return wp_historical_usage(f, key, a), key != {}
	case "Frozen_Usage":
		return wp_frozen_usage(f, key, a), key != {}
	case "Complete":
		if key == {} {return .Error, false}
		if a.slot < 0 && a.key.item >= 0 {
			return wp_advance(f, {event = {op = .Complete, key = key, outcome = .Success}}), true
		}
		if a.slot < 0 && a.key.item == -1 {
			return wp_advance(f, {event = {op = .Complete, key = key, outcome = .Success}}), true
		}
		return wp_complete(f, key, {a.cost == "reported", a.value}, a.cost != "unknown", a.tamper), true
	case "Cancel": return wp_advance(f, {event = {op = .Poll}}), true
	case "Stop_Confirmed":
		proposal, result := wp_stop_proposal(f, key, a.teardown)
		f.engine = result
		if !result.committed {return .Error, true}
		watch_pair_usage(&proposal, result, {a.cost == "reported", a.value},
		                 .Settle if a.cost != "unknown" else .Pending)
		op := rs.Operation.Watch_Meta
		if result.status == .Applied {
			fold := f.s.watch.current
			mode := rp.Watch_Debit.Handover if fold.next.next == .Handover else rp.Watch_Debit.Rerun
			_, verdict := rp.watch_debit(fold.budget, mode, 1)
			f.budget = verdict
			if verdict == .Applied {op = .Replace_Reserve}
		}
		advanced := wp_advance(f, {event = {op = op, key = key}}, proposal)
		if advanced != .Committed || op == .Replace_Reserve {return advanced, true}
		if f.budget == .Root_Limit {
			return wp_advance(f, {event = {op = .Stop, reason = .Watch_Budget}}), true
		}
		outcome := rs.Outcome.Timeout if result.status == .Applied else rs.Outcome.Lost
		return wp_advance(f, {event = {op = .Complete, key = key, outcome = outcome}}), true
	case "Tick": return wp_tick(f, key), key != {}
	case "Nudge_Result":
		if key == {} || a.mode != "Delivered" {return .Error, false}
		return wp_keyed(f, key, .Nudge_Result, .Delivered), true
	case: return .Error, false
	}
}

// Rebuild installs a new cursor. The old stamp must fail even while
// the selected identity, chain and revision still match.
@(private)
wp_rebuild :: proc(t: ^testing.T, f: ^Watchproof_Fixture) -> (Adv, bool) {
	s := f.s
	w := s.watch
	old_stamp := s.stamp
	before := watch_fold_totals(w.current)
	before_suffix := w.suffix
	_, anchor, encoded := st.watch_manifest_encode(w.input.manifest)
	if !testing.expect(t, encoded) {return .Error, false}
	fold := w.provisional
	fold^ = {}
	fold.reader = {dir = s.host_fd, device = s.device, previous = anchor}
	fold.plan, fold.route, fold.policy = s.binding.plan, w.current.route, w.input.policy
	fold.budget = {limit = s.header.limit, replacement_cap = w.input.policy.max_replacements}
	validate: st.Window_Validate
	if w.window != nil {
		validate = watch_window_validate
		rs.window_cache_clear(&w.window.caches[0])
		rs.window_cache_clear(&w.window.caches[1])
	}

	head, stamp, status := st.rebuild_watch(&s.owner, s.token, s.header, s.binding, s.ws_a, s.ws_b,
			result_reader, &s.result_ctx, watch_fold_record, fold, validate, w.window)
	if !testing.expect(t, status.reason == .None && head != nil && stamp.revision == old_stamp.revision &&
	                   stamp.identity == old_stamp.identity && stamp.digest == old_stamp.digest &&
	                   stamp.generation == old_stamp.generation && stamp.cursor != old_stamp.cursor, "rebuilt identity, chain and fresh cursor") {return .Error, false}
	s.head, s.stamp = head, stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	w.current, w.provisional = fold, w.current
	sample, lost := current_sample(s)
	stale, _ := st.recover_watch(&s.owner, s.token, old_stamp, s.head, s.binding, sample,
	                            {}, s.scratch, {}, validate, w.window)
	if !testing.expect_value(t, stale.status.reason, st.Reason.Stale) {return .Error, false}
	if is_terminal(s) {
		w.suffix = {}
		if !testing.expect_value(t, watch_suffix_read(s), st.Reason.None) ||
		   !testing.expect_value(t, w.suffix, before_suffix) {return .Error, false}
	}
	if !testing.expect_value(t, watch_fold_totals(fold), before) {return .Error, false}
	f.reopens += 1
	if is_terminal(s) {return .Frozen, true}
	adv := watch_recover(s, sample, lost)
	return adv, (adv == .Idle || adv == .Committed) && wp_refresh_keys(f)
}

@(private)
wp_seed_started :: proc(t: ^testing.T, f: ^Watchproof_Fixture) -> (rs.Key, bool) {
	f.now = 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	seed := f.keys[0]
	f.now = 2
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Dispatch, key = seed}}), Adv.Committed) {return {}, false}
	f.now = 3
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Complete, key = seed, outcome = .Success}}), Adv.Committed) {return {}, false}
	f.now = 4
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	key := f.keys[1]
	f.now = 5
	if !testing.expect_value(t, wp_claim(f, key), Adv.Committed) {return {}, false}
	f.now = 6
	return key, testing.expect_value(t, wp_keyed(f, key, .Start), Adv.Committed)
}

@(private = "file")
watchproof_window_join_uses_selected_nudge_room_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 1, 1, 3, true) {return}
	key, started := wp_seed_started(t, f)
	if !started {return}
	f.now = 7
	if !testing.expect_value(t, wp_keyed(f, key, .Heartbeat), Adv.Committed) {return}
	line := watch_line(f.s.watch.current, key.ticket)
	i := mon_attempt(&line.engine, key)
	if !testing.expect(t, i >= 0 && line.engine.attempts[i].last_progress_ms == 6 &&
	                   line.engine.attempts[i].last_heartbeat_ms == 7, "Epoch timer last_progress_ms") {return}
	f.now = 2006
	if !testing.expect_value(t, wp_tick(f, key), Adv.Committed) ||
	   !testing.expect_value(t, f.engine.effect.kind, rc.Effect_Kind.Send_Nudge) {return}
	f.now = 2007
	if !testing.expect_value(t, wp_keyed(f, key, .Nudge_Result, .Delivered), Adv.Committed) {return}
	f.now = 2008
	if !testing.expect_value(t, wp_complete(f, key, {true, 7}, true, "none"), Adv.Committed) {return}
	if !testing.expect(t, watch_fold_totals(f.s.watch.current).units == 7, "Pair closure units") {return}
	f.now = 2009
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	s := f.s
	testing.expect(t, s.head.terminal.cause == .Step_Limit && s.head.scheduler.used == 2 &&
	                  s.watch.current.budget.nudges == 1 && !journal_cache(s.watch.window, s.head).cursor.window.joined,
	                  "Join claim selected cause, issued and joined")
	_ = wp_replay(t, f)
}

@(private = "file")
watchproof_answer_requires_one_definite_transport_receipt_case :: proc(t: ^testing.T) {
	deliveries := [?]ad.Codex_Steer_Result{.Delivered, .Failed, .Unknown}
	for delivery in deliveries {
		buf: [posix.PATH_MAX + 1]u8
		root := wp_root(t, &buf)
		if root == "" {return}
		defer testing.expect(t, os.remove_all(root) == nil)
		f, err := new(Watchproof_Fixture)
		if !testing.expect(t, err == nil) {return}
		defer wp_close(t, f)
		if !wp_open(t, f, root, 2, 2, 6, false) {return}
		key, started := wp_seed_started(t, f)
		if !started {return}
		s := f.s
		live := &s.watch.live[0]
		binding := ad.Codex_Steer_Binding(17)
		watch_observe(live, binding)
		f.now = 7
		if !testing.expect_value(t, wp_keyed(f, key, .Heartbeat), Adv.Committed) {return}
		f.now = 2006
		if !testing.expect_value(t, wp_tick(f, key), Adv.Committed) ||
		   !testing.expect_value(t, f.engine.effect.kind, rc.Effect_Kind.Send_Nudge) {return}
		line := watch_line(s.watch.current, key.ticket)
		ordinal := f.engine.effect.ordinal
		due := min(watch_add_ms(f.now, s.watch.input.policy.grace_ms), u64(8005))
		if !testing.expect(t, line.pending == ordinal && s.watch.current.budget.nudges == 1 &&
		                   watch_send(&live.mail, {binding, ordinal, due, WP_PROMPT}, 0)) {return}
		_, wrong := watch_command(live, binding + 1)
		command, first := watch_command(live, binding)
		_, second := watch_command(live, binding)
		if !testing.expect(t, !wrong && first && command.ordinal == ordinal && !second, "Answer command take") {return}
		f.now = 2007
		i := mon_attempt(&line.engine, key)
		if !testing.expect(t, i >= 0) {return}
		p := wp_proposal(f, line, {
			id = line.engine.revision + 1, op = .Progress, key = key,
			seq = line.engine.attempts[i].last_seq + 1, progress = .Output,
		})
		p.sequence, p.input.producer_first, p.input.producer_count = 1, 1, 1
		ring_reset(&live.ring, line.epoch, key)
		watch_output(live, 1, .Output, 1)
		if !testing.expect_value(t, wp_advance(f, {event = {op = .Progress, key = key}}, p), Adv.Committed) {return}
		line = watch_line(s.watch.current, key.ticket)
		if !testing.expect(t, line.engine.nudges[i][0].state == .Answered && line.pending == ordinal &&
		                   !watch_delivery_resolved(live, line, i)) {return}
		f.now = 2008
		watch_delivery(live, binding + 1, ordinal, .Unknown)
		watch_delivery(live, binding, ordinal + 1, .Unknown)
		unmatched, _ := watch_result(live, ordinal, false)
		if !testing.expect_value(t, unmatched, rc.Nudge_Result.None) {return}
		watch_delivery(live, binding, ordinal, delivery)
		watch_delivery(live, binding, ordinal, .Delivered)
		outcome, watermark := watch_result(live, ordinal, false)
		want := rc.Nudge_Result.Delivered
		if delivery == .Failed {want = .Failed}
		if delivery == .Unknown {want = .Unknown}
		if !testing.expect(t, outcome == want && watermark == 1, "Answer callback result and watermark") {return}
		if !testing.expect_value(t, wp_keyed(f, key, .Nudge_Result, outcome), Adv.Committed) {return}
		watch_delivery_clear(&live.mail)
		line = watch_line(s.watch.current, key.ticket)
		state := rc.inspect(&line.engine)
		if !testing.expect(t, line.pending == 0 && s.watch.current.budget.nudges == 1 &&
		                   line.engine.nudges[i][0].state == .Answered) {return}
		if delivery == .Unknown {
			testing.expect(t, state.cause == .Uncertain && !watch_delivery_resolved(live, line, i))
		} else {
			testing.expect(t, state.cause == .None && watch_delivery_resolved(live, line, i))
		}
		_ = wp_replay(t, f)
	}
}

@(private = "file")
wp_stop_proposal :: proc(f: ^Watchproof_Fixture, key: rs.Key, joined: bool) -> (Watch_Proposal, rc.Result) {
	s := f.s
	fold := s.watch.current
	line := watch_line(fold, key.ticket)
	if line == nil {return {}, {}}
	p := Watch_Proposal{input = {
		sample = {now_ms = f.now}, route = fold.route,
		request = {id = line.engine.revision + 1, op = .Stop_Confirmed, key = key},
	}}
	p.input.teardown = {key = key, exited = true, joined = joined, retired = true, effects = .None_Outstanding}
	result := rc.replay_watch_input(&line.engine, &fold.next, s.head, p.input)
	return p, result
}

@(private = "file")
watchproof_replace_rejects_unjoined_and_uncharged_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 2, 2, 6, false) {return}
	key, started := wp_seed_started(t, f)
	if !started {return}
	f.now = 2006
	if !testing.expect_value(t, wp_tick(f, key), Adv.Committed) ||
	   !testing.expect_value(t, f.engine.effect.kind, rc.Effect_Kind.Stop_Attempt) {return}
	f.now = 2007
	_, denied := wp_stop_proposal(f, key, false)
	if !testing.expect(t, denied.status == .Denied && denied.reason == .Teardown, "Replace confirmation joined") {return}
	proposal, allowed := wp_stop_proposal(f, key, true)
	if !testing.expect(t, allowed.committed && allowed.status == .Applied, "Replace definitive stop") {return}
	watch_pair_usage(&proposal, allowed, {}, .Settle)

	s := f.s
	command := rs.Command{event = {op = .Replace_Reserve, key = key}}
	sample := rs.Sample{now_ms = f.now}
	decision := watch_scheduler_prepare(s, sample, command)
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	w := s.watch
	selection: Watch_Selection
	stamp := s.stamp
	if !testing.expect_value(t, watch_prepare_delta(w.current, w.provisional, s.head, s.scratch,
	                          stamp, decision.record, proposal, &selection), st.Reason.None) {return}
	if !testing.expect(t, selection.attachment != {} && w.provisional.budget.replacements == 1,
	                   "Replace selected R") {return}
	if !testing.expect(t, s.stamp == stamp && s.head.revision == stamp.revision &&
	                   w.current.budget.replacements == 0, "staged replacement leaves predecessor selected") {return}
	if !wp_replay(t, f) {return}
	row := w.provisional.reader.last
	if !testing.expect(t, row.count == 1 && row.changes[0].charge == 1 && row.changes[0].accounting != {}) {return}
	row.changes[0].charge = 0
	bytes, digest, encoded := st.encode_watch_delta(row, decision.record)
	if !testing.expect(t, encoded) {return}
	ref, staged := watch_stage_blob(s.host_fd, s.device, bytes[:], w.provisional.scratch[:])
	if !testing.expect(t, staged == .None && ref.hash == digest) {return}
	w.provisional^ = w.current^
	if !testing.expect(t, !watch_fold_record(w.provisional, s.head, s.scratch, stamp.digest, digest, digest, decision.record),
	                   "Replace fold charge-stripped delta") {return}
	if !testing.expect_value(t, wp_advance(f, command, proposal), Adv.Committed) {return}
	entry := f.keys[key.ticket.serial - 1]
	testing.expect(t, entry.ticket == key.ticket && entry.attempt > key.attempt &&
	                  s.watch.current.budget.replacements == 1 && s.watch.current.budget.issued == 2)
	_ = wp_replay(t, f)
}

@(private = "file")
watchproof_boundary_vectors_case :: proc(t: ^testing.T) {
	totals := rc.Totals{units = max(u64) - 7, launches = 1, reported_n = 1}
	if !testing.expect(t, watch_totals_add(&totals, {units = 7, launches = 1, reported_n = 1}) &&
	                   totals.units == max(u64) && totals.reported_n == 2, "Pair exact maximum") {return}
	before := totals
	testing.expect(t, !watch_totals_add(&totals, {units = 1}) && totals == before, "Pair one over maximum")
	testing.expect(t, !watch_totals_add(&totals, {overflow = true}) && totals == before)
	budget := rp.Watch_Budget{limit = 256, replacement_cap = 32, issued = 191, nudges = 32, replacements = 32}
	next, applied := rp.watch_debit(budget, .Issue, 1)
	testing.expect(t, applied == .Applied && next.issued == 192)
	modes := [?]rp.Watch_Debit{.Rerun, .Handover}
	for mode in modes {
		unchanged, denied := rp.watch_debit(next, mode, 1)
		testing.expect(t, unchanged == next && denied == .Restart_Cap)
	}
	unchanged, denied := rp.watch_debit(next, .Nudge, 1)
	testing.expect(t, unchanged == next && denied == .Root_Limit)
	unchanged, denied = rp.watch_debit(next, .Issue, 0)
	testing.expect(t, unchanged == next && denied == .Invalid)
	unchanged, denied = rp.watch_debit(next, .Issue, 3)
	testing.expect(t, unchanged == next && denied == .Invalid)
	testing.expect(t, watch_add_ms(max(u64) - 1, 2000) == max(u64))
	facts := rp.Stop_Facts{stop_confirmed = true, effects_safe = true, next_eligible = true,
	                      old_attempt = 32, attempt_bound = 33, allowance_used = 31,
	                      max_replacements = 32, root_used = 255, root_limit = 256}
	testing.expect_value(t, rp.replacement_allowed(facts), rp.Deny.None)
	facts.old_attempt = 33
	testing.expect_value(t, rp.replacement_allowed(facts), rp.Deny.Attempt_Bound)
}
@(private = "file")
watchproof_frozen_suffix_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 2, 2, 6, false) {return}
	key, started := wp_seed_started(t, f)
	if !started {return}
	s := f.s
	f.now, f.cancel = 8, true
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Poll}}), Adv.Committed) {return}
	f.cancel = false
	frozen := s.stamp
	row := Watch_Settlement{
		key = key, cost = {present = true, units = 7},
		evidence = {reason = .Cancelled, cleanup = .Succeeded, turn_ran = true, terminal_receipt = true},
	}
	if !testing.expect(t, s.head.terminal.cause == .Cancelled && watch_frozen_outstanding(s, key)) ||
	   !testing.expect_value(t, watch_suffix_select(s, row), st.Reason.None) ||
	   !testing.expect_value(t, watch_suffix_select(s, row), st.Reason.Invalid) ||
	   !testing.expect(t, s.stamp == frozen && s.watch.suffix.count == 1, "suffix leaves terminal head unchanged") {return}

	for _ in 0 ..< 2 {
		adv, ok := wp_rebuild(t, f)
		if !testing.expect(t, ok && adv == .Frozen && s.stamp.digest == frozen.digest &&
		                   s.stamp.revision == frozen.revision && watch_fold_totals(s.watch.current).units == 7) ||
		   !wp_replay(t, f) {return}
	}

	// Rebind the already-used key into a well-formed physical second suffix
	// with correct ancestry. Rejection must come from the selected-key fold.
	line := watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && line.suffix_settled) {return}
	row.image = line.image
	duplicate := watch_suffix_encode(frozen.digest, s.watch.suffix.last, row)
	name_buf: [14]u8
	if !testing.expect_value(t, write_immutable(s.host_fd, watch_suffix_name(&name_buf, 1),
	                          duplicate[:], s.device), st.Reason.None) {return}
	// Re-read from the journal prefix with an untouched fold.
	_, anchor, encoded := st.watch_manifest_encode(s.watch.input.manifest)
	if !testing.expect(t, encoded) {return}
	w := s.watch
	fold := w.provisional
	fold^ = {}
	fold.reader = {dir = s.host_fd, device = s.device, previous = anchor}
	fold.plan, fold.route, fold.policy = s.binding.plan, w.current.route, w.input.policy
	fold.budget = {limit = s.header.limit, replacement_cap = w.input.policy.max_replacements}
	head, stamp, status := st.rebuild_watch(&s.owner, s.token, s.header, s.binding, s.ws_a, s.ws_b,
		result_reader, &s.result_ctx, watch_fold_record, fold)
	if !testing.expect(t, status.reason == .None && head != nil && stamp.digest == frozen.digest) {return}
	s.head, s.stamp = head, stamp
	w.current, w.provisional, w.suffix = fold, w.current, {}
	testing.expect_value(t, watch_suffix_read(s), st.Reason.Corrupt)
	testing.expect(t, s.stamp.digest == frozen.digest && s.stamp.revision == frozen.revision)
}

@(private = "file")
watchproof_refill_rejects_sibling_attachment_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 2, 2, 4, true) {return}
	first, ok := wp_seed_started(t, f)
	if !ok {return}
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	second := f.keys[2]
	f.now += 1
	if !testing.expect_value(t, wp_claim(f, second), Adv.Committed) {return}
	f.now += 1
	if !testing.expect_value(t, wp_keyed(f, second, .Start), Adv.Committed) {return}

	s := f.s
	w := s.watch
	predecessor := s.stamp
	f.now += 1
	sample := rs.Sample{now_ms = f.now}
	attachments: [2]st.Digest
	commands: [2]rs.Command
	proposals: [2]Watch_Proposal
	keys := [2]rs.Key{first, second}
	for key, i in keys {
		line := watch_line(w.current, key.ticket)
		if !testing.expect(t, line != nil) {return}
		attempt := mon_attempt(&line.engine, key)
		if !testing.expect(t, attempt >= 0) {return}
		commands[i] = {event = {op = .Watch_Meta, key = key}}
		proposals[i] = wp_proposal(f, line, {
			id = line.engine.revision + 1, op = .Heartbeat, key = key,
			seq = line.engine.attempts[attempt].last_seq + 1,
		})
		proposals[i].input.session = {state = .Live_Conversational, bound = line.epoch}
		decision := watch_scheduler_prepare(s, sample, commands[i])
		if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
		selection: Watch_Selection
		if !testing.expect_value(t, watch_prepare_delta(w.current, w.provisional, s.head, s.scratch,
		                          predecessor, decision.record, proposals[i], &selection), st.Reason.None) {return}
		attachments[i] = selection.attachment
	}
	if !testing.expect(t, attachments[0] != attachments[1] && s.stamp == predecessor) {return}
	decision := watch_scheduler_prepare(s, sample, commands[0])
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	w.provisional^ = w.current^
	if !testing.expect(t, !watch_fold_record(w.provisional, s.head, s.scratch, predecessor.digest,
	                                        attachments[0], attachments[1], decision.record),
	                   "reject same-prefix sibling metadata") ||
	   !testing.expect_value(t, wp_advance(f, commands[0], proposals[0]), Adv.Committed) {return}
	testing.expect(t, w.current.reader.previous == attachments[0] &&
	                  watch_line(w.current, first.ticket).session == .Live_Conversational &&
	                  watch_line(w.current, second.ticket).session == .Absent)
	_ = wp_replay(t, f)
}

@(private = "file")
watchproof_refill_recovery_freezes_dispatched_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 2, 2, 4, true) {return}
	started, ok := wp_seed_started(t, f)
	if !ok {return}
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	reserved := f.keys[2]
	s := f.s
	before := s.stamp
	f.now += 1
	adv, recovered := wp_rebuild(t, f)
	running_receipt, running_closed := rs.receipt(s.head, started.ticket)
	waiting_receipt, waiting_closed := rs.receipt(s.head, reserved.ticket)
	budget := s.watch.current.budget
	if !testing.expect(t, recovered && adv == .Committed && s.stamp.cursor != before.cursor &&
	                   s.stamp.revision == before.revision + 1 && s.stamp.digest != before.digest &&
	                   s.head.terminal.cause == .Ambiguous && s.head.terminal.uncertain_count == 1 &&
	                   s.head.terminal.uncertain[0] == started && len(rs.active_view(s.head)) == 0 &&
	                   running_closed && running_receipt.disposition == .Uncertain &&
	                   waiting_closed && waiting_receipt.disposition == .Unlaunched &&
	                   budget.issued == 3 && budget.nudges == 0 && budget.replacements == 0 &&
	                   f.keys[2] == reserved, "mandatory recovery freezes both existing keys") ||
	   !testing.expect_value(t, watch_fold_totals(s.watch.current), rc.Totals{launches = 1, pending_n = 1}) ||
	   !wp_replay(t, f) {return}
	frozen := s.stamp
	f.now += 1
	adv, recovered = wp_rebuild(t, f)
	if !testing.expect(t, recovered && adv == .Frozen && s.stamp.cursor != frozen.cursor &&
	                   s.stamp.revision == frozen.revision && s.stamp.digest == frozen.digest) {return}
	testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Frozen)
	testing.expect(t, s.stamp.digest == frozen.digest)
	_ = wp_replay(t, f)
}

@(private = "file")
watchproof_refill_regressed_reserve_freezes_case :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	if !wp_open(t, f, root, 3, 2, 5, true) {return}
	first, ok := wp_seed_started(t, f)
	if !ok {return}
	f.now = 7
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	second := f.keys[2]
	f.now = 8
	if !testing.expect_value(t, wp_claim(f, second), Adv.Committed) {return}
	f.now = 9
	if !testing.expect_value(t, wp_keyed(f, second, .Start), Adv.Committed) {return}
	f.now = 10
	if !testing.expect_value(t, wp_keyed(f, first, .Heartbeat), Adv.Committed) {return}
	f.now = 2006
	if !testing.expect_value(t, wp_tick(f, first), Adv.Committed) {return}
	s := f.s
	before := s.stamp
	f.now = 11
	decision := watch_scheduler_prepare(s, {now_ms = f.now}, {event = {op = .Reserve}})
	if !testing.expect(t, decision.status == .Prepared && decision.record.event == (rs.Event{op = .Poll}) &&
	                   decision.record.issued_count == 0 && decision.record.now_ms == 11,
	                   "scheduler gives clock regression priority over capacity") ||
	   !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	testing.expect(t, s.stamp.revision == before.revision + 1 && s.head.last_ms == 2006 &&
	                  s.head.terminal.cause == .Timeout && s.head.terminal.uncertain_count == 2 &&
	                  s.watch.current.budget.issued == 3 && s.watch.current.budget.nudges == 1 &&
	                  s.watch.current.reader.last.count == 0 && f.keys[3] == {})
	_ = wp_replay(t, f)
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_window_join_uses_selected_nudge_room :: proc(t: ^testing.T) {
		watchproof_window_join_uses_selected_nudge_room_case(t)
	}

	@(test)
	watchproof_answer_requires_one_definite_transport_receipt :: proc(t: ^testing.T) {
		watchproof_answer_requires_one_definite_transport_receipt_case(t)
	}

	@(test)
	watchproof_replace_rejects_unjoined_and_uncharged :: proc(t: ^testing.T) {
		watchproof_replace_rejects_unjoined_and_uncharged_case(t)
	}

	@(test)
	watchproof_boundary_vectors :: proc(t: ^testing.T) {
		watchproof_boundary_vectors_case(t)
	}
	@(test)
	watchproof_frozen_suffix :: proc(t: ^testing.T) {
		watchproof_frozen_suffix_case(t)
	}
	@(test)
	watchproof_refill_rejects_sibling_attachment :: proc(t: ^testing.T) {
		watchproof_refill_rejects_sibling_attachment_case(t)
	}
	@(test)
	watchproof_refill_recovery_freezes_dispatched :: proc(t: ^testing.T) {
		watchproof_refill_recovery_freezes_dispatched_case(t)
	}
	@(test)
	watchproof_refill_regressed_reserve_freezes :: proc(t: ^testing.T) {
		watchproof_refill_regressed_reserve_freezes_case(t)
	}
}
