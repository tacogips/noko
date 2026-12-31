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
import q "../../vendor/raven/quint-odin"

@(private = "file")
WP_BOOT :: [16]u8{0 = 9}

@(private = "file")
WP_PROMPT :: "continue the offline fixture"

@(private = "file")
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
	engine: rc.Result,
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
@(private = "file")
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

@(private = "file")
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

@(private = "file")
wp_advance :: proc(f: ^Watchproof_Fixture, command: rs.Command, proposal: Watch_Proposal = {}) -> Adv {
	s := f.s
	sample, lost := current_sample(s)
	adv := watch_advance(s, sample, command, lost, proposal)
	if adv == .Committed {
		for entry in rs.active_view(s.head) {
			serial := entry.key.ticket.serial
			if serial < 1 || serial > len(f.keys) {return .Error}
			i := serial - 1
			if f.keys[i] != entry.key {
				f.keys[i] = entry.key
				f.generations[i] += 1
			}
		}
	}
	return adv
}

@(private = "file")
wp_key :: proc(f: ^Watchproof_Fixture, key: wp.Key) -> rs.Key {
	if key.serial == 0 || key.serial > len(f.keys) {return {}}
	if f.generations[key.serial - 1] != key.attempt {return {}}
	return f.keys[key.serial - 1]
}

@(private = "file")
wp_proposal :: proc(f: ^Watchproof_Fixture, line: ^Watch_Lineage, req: rc.Request) -> Watch_Proposal {
	s := f.s
	p := Watch_Proposal{input = {sample = {now_ms = f.now}, route = s.watch.current.route, request = req}}
	p.input.session.state = line.session
	if line.session == .Live_Conversational {p.input.session.bound = line.epoch}
	return p
}

@(private = "file")
wp_claim :: proc(f: ^Watchproof_Fixture, key: rs.Key) -> Adv {
	s := f.s
	line := watch_line(s.watch.current, key.ticket)
	if line == nil {return .Error}
	_, text, ok := watch_input(s, key)
	if !ok {return .Error}
	req := rc.Request{id = line.engine.revision + 1, op = .Claim, key = key,
	                  input_rev = input_revision(text), final_bytes = u64(len(text))}
	req.auth = watch_auth(s.watch.current.route, s.head.revision, s.header.limit, req, key, req.input_rev)
	p := wp_proposal(f, line, req)
	p.input.assembly = ref_of(transmute([]u8)text)
	return wp_advance(f, {event = {op = .Dispatch, key = key}}, p)
}

@(private = "file")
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

@(private = "file")
wp_complete :: proc(f: ^Watchproof_Fixture, key: rs.Key, cost: rc.Cost, definite: bool, tamper: string) -> Adv {
	s := f.s
	fold := s.watch.current
	line := watch_line(fold, key.ticket)
	if line == nil {return .Error}
	i := mon_attempt(&line.engine, key)
	if i < 0 {return .Error}
	a := line.engine.attempts[i]
	p := wp_proposal(f, line, {
		id = line.engine.revision + 1, op = .Complete, key = key,
		seq = a.last_seq + 1, outcome = .Success,
	})
	f.engine = rc.replay_watch_input(&line.engine, &fold.next, s.head, p.input)
	if !f.engine.committed || f.engine.status != .Applied {return .Error}
	watch_pair_usage(&p, f.engine, cost, .Settle if definite else .Pending)
	switch tamper {
	case "none":
	case "key": p.usage.request.key.attempt += 1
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
@(private = "file")
wp_replay :: proc(t: ^testing.T, f: ^Watchproof_Fixture) -> bool {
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
	head, stamp, status := st.replay_watch(&s.owner, s.token, s.header, s.binding, &pair[0], &pair[1],
		result_reader, &s.result_ctx, watch_fold_record, fold, window = validate, window_ctx = &j)
	if !testing.expect_value(t, status.reason, st.Reason.None) || !testing.expect(t, head != nil) {return false}
	if is_terminal(s) {
		selected, suffix := w.current, w.suffix
		w.current, w.suffix = fold, {}
		reason := watch_suffix_read(s)
		replayed := w.suffix
		w.current, w.suffix = selected, suffix
		if !testing.expect(t, reason == .None && suffix == replayed, "frozen suffix matches selected head") {return false}
	}
	if !testing.expect(t, head^ == s.head^) ||
	   !testing.expect(t, stamp.identity == s.stamp.identity && stamp.revision == s.stamp.revision &&
	                   stamp.digest == s.stamp.digest, "selected identity, revision and chain digest") ||
	   !testing.expect(t, fold.budget == w.current.budget && fold.reader.previous == w.current.reader.previous &&
	                   fold.lines == w.current.lines && fold.retired == w.current.retired,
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

@(private = "file")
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
@(private = "file")
wp_apply_refill :: proc(f: ^Watchproof_Fixture, a: wp.Action) -> (Adv, bool) {
	f.now, f.cancel = a.at, a.op == "Cancel"
	key := wp_key(f, a.key)
	switch a.op {
	case "Stutter": return .Idle, true
	case "Reserve", "Join": return wp_advance(f, {event = {op = .Reserve}}), true
	case "Dispatch":
		if key == {} {return .Error, false}
		if a.slot >= 0 {return wp_claim(f, key), true}
		return wp_advance(f, {event = {op = .Dispatch, key = key}}), true
	case "Start":
		return wp_keyed(f, key, .Start), key != {}
	case "Complete":
		if key == {} {return .Error, false}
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
	case "Nudge_Result": return wp_keyed(f, key, .Nudge_Result, .Delivered), key != {}
	case: return .Error, false
	}
}

// Rebuild installs a new cursor. The old stamp must fail even while
// the selected identity, chain and revision still match.
@(private = "file")
wp_rebuild :: proc(t: ^testing.T, f: ^Watchproof_Fixture) -> (Adv, bool) {
	s := f.s
	w := s.watch
	old_stamp := s.stamp
	before := watch_fold_totals(w.current)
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
	                   stamp.cursor != old_stamp.cursor, "rebuilt identity, chain and fresh cursor") {return .Error, false}
	s.head, s.stamp = head, stamp
	s.scratch = s.ws_b if head == s.ws_a else s.ws_a
	w.current, w.provisional = fold, w.current
	sample, lost := current_sample(s)
	stale, _ := st.recover_watch(&s.owner, s.token, old_stamp, s.head, s.binding, sample,
	                            {}, s.scratch, {}, validate, w.window)
	if !testing.expect_value(t, stale.status.reason, st.Reason.Stale) {return .Error, false}
	if is_terminal(s) {
		w.suffix = {}
		if !testing.expect_value(t, watch_suffix_read(s), st.Reason.None) {return .Error, false}
	}
	if !testing.expect_value(t, watch_fold_totals(fold), before) {return .Error, false}
	if is_terminal(s) {return .Frozen, true}
	return watch_recover(s, sample, lost), true
}

@(private = "file")
Watchproof_Rows :: struct {
	expected: q.List,
	fixture: ^Watchproof_Fixture,
	t: ^testing.T,
	n: int,
}

@(private = "file")
wp_check_row :: proc(ctx: rawptr, _, _, _: st.Digest, r: rs.Record) -> bool {
	scan := (^Watchproof_Rows)(ctx)
	if scan.n >= len(scan.expected) {return false}
	value, shaped := scan.expected[scan.n].(q.Record)
	if !shaped {return false}
	row, err := wp.decode_row(value)
	if err != nil {return false}
	scan.n += 1
	kind := fmt_operation(r.event.op)
	key := r.event.key
	if r.event.op == .Reserve && r.issued_count == 1 {key = r.issued[0]}
	if r.terminal.cause != .None && r.issued_count == 0 {kind = "Stop"}
	count := r.issued_count if r.event.op == .Reserve else 0
	serial := key.ticket.serial
	item := -1
	if serial != 0 && key.ticket.step == 1 {item = int(key.ticket.item)}
	if serial != 0 && key.ticket.step == 2 {item = -2}
	f := scan.fixture
	expected_attempt: u32
	if serial > 0 && serial <= len(f.keys) && f.generations[serial - 1] == 1 {expected_attempt = 1}
	return testing.expectf(scan.t, r.revision == u64(scan.n) + 1 &&
	       row.kind == kind && row.sample == r.now_ms && row.issued_count == count &&
	       row.key == (wp.Key{serial, item, expected_attempt}),
	       "selected row %d expected %s key %v at %d count %d, got %s key %v at %d count %d",
	       scan.n, row.kind, row.key, row.sample, row.issued_count,
	       kind, wp.Key{serial, item, expected_attempt}, r.now_ms, count)
}

@(private = "file")
fmt_operation :: proc(op: rs.Operation) -> string {
	#partial switch op {
	case .Reserve: return "Reserve"
	case .Dispatch: return "Dispatch"
	case .Complete: return "Complete"
	case .Stop, .Poll: return "Stop"
	case .Watch_Meta: return "Start"
	case .Recover: return "Recover"
	case .Replace_Reserve: return "Replace_Reserve"
	case .Progress: return "Progress"
	}
	return "Unknown"
}

@(private = "file")
wp_check_cursor :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record, step: int) -> bool {
	next, ne := q.expect_int(q.field_value(state, "next"), u32)
	done, de := q.expect_set(q.field_value(state, "done"))
	dropped, dre := q.expect_set(q.field_value(state, "dropped"))
	joined, je := q.expect_bool(q.field_value(state, "joined"))
	outputs, oe := q.expect_list(q.field_value(state, "outputs"))
	size, se := q.expect_int(q.field_value(state, "size"), u32)
	if !testing.expect(t, ne == nil && de == nil && dre == nil && je == nil && oe == nil && se == nil) {return false}
	s := f.s
	actual_next, actual_done, actual_dropped: u32
	for key in f.keys {
		if key.ticket.serial != 0 && fr.plan_node_kind(s.binding.plan, key.ticket.step) == .Agent {
			actual_next += 1
			if receipt, exists := rs.receipt(s.head, key.ticket); exists {
				if receipt.disposition == .Success {actual_done += 1}
				if receipt.disposition == .Uncertain || receipt.disposition == .Unlaunched {actual_dropped += 1}
			}
		}
	}
	if size > 254 || !testing.expectf(t, next == actual_next && len(done) == int(actual_done) &&
	   len(dropped) == int(actual_dropped), "step %d cursor next/done/dropped", step) {return false}
	sets := [2]q.Set{done, dropped}
	for set, index in sets {
		for v in set {
			item, err := q.expect_int(v, u32)
			if err != nil || item >= next || item >= size {return false}
			receipt, exists := rs.receipt(s.head, f.keys[item + 1].ticket)
			if !testing.expect(t, exists &&
			   (receipt.disposition == .Success if index == 0 else
			    receipt.disposition == .Uncertain || receipt.disposition == .Unlaunched)) {return false}
		}
	}
	join := f.keys[size + 1]
	if !testing.expectf(t, joined == (join.ticket.serial != 0), "step %d cursor joined", step) {return false}
	if !joined {return testing.expect_value(t, len(outputs), 0)}
	if j := s.watch.window; j != nil {
		cache := journal_cache(j, s.head)
		if cache == nil {return false}
		cursor := &cache.cursor.window
		if !testing.expect(t, cursor.next == next && cursor.done == actual_done &&
		                   cursor.dropped == actual_dropped && cursor.joined == joined) {return false}
	}
	_, text, valid := watch_input(s, join)
	expected: [254 * 6 + 2]u8
	expected[0] = '['
	n := 1
	for v, idx in outputs {
		item, err := q.expect_int(v, u32)
		if err != nil || item != u32(idx) || item >= size {return false}
		if idx > 0 {expected[n] = ','; n += 1}
		part := [5]u8{'"', '0' + u8(item / 100), '0' + u8(item / 10 % 10), '0' + u8(item % 10), '"'}
		n += copy(expected[n:], part[:])
	}
	expected[n] = ']'
	return testing.expectf(t, valid && len(outputs) == int(size) && text == string(expected[:n+1]),
	                       "step %d ordered join input", step)
}

@(private = "file")
wp_check_refill :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record, adv: Adv, step: int, op: string) -> bool {
	head, err := wp.decode_head(state)
	if !testing.expect(t, err == nil) {return false}
	status, se := q.expect_string(q.field_value(state, "status"))
	term, te := q.expect_string(q.field_value(state, "term"))
	if !testing.expect(t, se == nil && te == nil) {return false}
	s := f.s
	w := s.watch.current
	if !testing.expectf(t, head.rev + 1 == s.head.revision, "step %d %s head.rev expected %d got %d", step, op, head.rev, s.head.revision - 1) ||
	   !testing.expectf(t, head.issued == w.budget.issued && head.issued == s.head.scheduler.used,
	                    "step %d %s head.i expected %d got %d", step, op, head.issued, w.budget.issued) ||
	   !testing.expectf(t, head.nudges == w.budget.nudges, "step %d %s head.n expected %d got %d", step, op, head.nudges, w.budget.nudges) ||
	   !testing.expectf(t, head.replacements == w.budget.replacements, "step %d %s head.r expected %d got %d", step, op, head.replacements, w.budget.replacements) ||
	   !testing.expectf(t, term == fmt_cause(s.head.terminal.cause), "step %d %s terminal %s, production %v", step, op, term, s.head.terminal.cause) {return false}
	if op != "Stutter" && op != "Reopen" && !testing.expectf(t,
	   (adv == .Committed && status == "Prepared") || (adv == .Idle && status == "Idle") ||
	   (adv == .Error && (status == "Refused" || status == "Invalid" || status == "Conflict")),
	   "step %d %s status %s, production %v", step, op, status, adv) {return false}
	totals := watch_fold_totals(w)
	fields := [?]struct{name: string, value: u32}{
		{"launched", totals.launches}, {"reported", totals.reported_n}, {"pending", totals.pending_n},
		{"unreported", totals.unreported_n}, {"zero", totals.zero_n},
	}
	for field in fields {
		v, e := q.expect_int(q.field_value(state, field.name), u32)
		if !testing.expectf(t, e == nil && v == field.value, "step %d %s %s expected %d got %d",
		                   step, op, field.name, v, field.value) {return false}
	}
	retired, retired_err := q.expect_int(q.field_value(state, "retiredUnits"), u64)
	active, active_err := q.expect_int(q.field_value(state, "activeUnits"), u64)
	overflow, overflow_err := q.expect_bool(q.field_value(state, "overflow"))
	active_totals: rc.Totals
	for &line in w.lines {
		if !watch_totals_add(&active_totals, rc.inspect(&line.engine).totals) {active_totals.overflow = true; break}
	}
	if !testing.expectf(t, retired_err == nil && retired == w.retired.units, "step %d %s retiredUnits", step, op) ||
	   !testing.expectf(t, active_err == nil && (active == active_totals.units || active_totals.overflow), "step %d %s activeUnits", step, op) ||
	   !testing.expectf(t, overflow_err == nil && overflow == totals.overflow, "step %d %s overflow", step, op) {return false}
	scan := Watchproof_Rows{head.rows, f, t, 0}
	stamp, checked := st.inspect_watch(&s.owner, s.token, s.header, wp_check_row, &scan)
	return wp_check_cursor(t, f, state, step) &&
	       testing.expect_value(t, checked.reason, st.Reason.None) &&
	       testing.expect(t, scan.n == len(head.rows) && stamp.revision == s.stamp.revision && stamp.digest == s.stamp.digest) &&
	       wp_replay(t, f)
}

@(private = "file")
fmt_cause :: proc(cause: rs.Cause) -> string {
	#partial switch cause {
	case .None: return "None"
	case .Cancelled: return "Cancelled"
	case .Timeout: return "Timeout"
	case .Ambiguous: return "Ambiguous"
	case .Step_Limit: return "Step_Limit"
	}
	return "Unexpected"
}

@(private = "file")
watchproof_refill_witness_case :: proc(t: ^testing.T) {
	path := os.get_env_alloc("NOKO_WATCHPROOF_REFILL_ITF", context.allocator)
	defer delete(path)
	if !testing.expect(t, path != "", "set NOKO_WATCHPROOF_REFILL_ITF to a refill ITF file") {return}
	trace: q.Trace
	defer q.destroy_trace(&trace)
	err, io := q.read_trace(&trace, path, context.allocator)
	if !testing.expect(t, err == nil && io == nil && len(trace.states) >= 1) {return}

	dir_buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &dir_buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil, "remove private watchproof store")
	f, alloc := new(Watchproof_Fixture)
	if !testing.expect(t, alloc == nil) {return}
	defer wp_close(t, f)
	for raw, step in trace.states {
		row, row_err := q.expect_record(raw)
		act, act_err := wp.decode_action(row, .Refill)
		state, state_err := q.expect_record(q.field_value(row, "s"))
		if !testing.expectf(t, row_err == nil && act_err == nil && state_err == nil,
		                    "%s step %d invalid ITF", path, step) {return}
		if step == 0 {
			init, init_err := wp.decode_head(state)
			if !testing.expect(t, act.op == "init" && init_err == nil && init.rev == 0 && init.issued == 0 && init.nudges == 0 && init.replacements == 0) {return}
			continue
		}
		if f.s == nil {
			if act.op == "Stutter" {continue}
			if !testing.expect(t, act.op == "configure" && (act.mode == "Window" || act.mode == "Normal")) ||
			   !wp_open(t, f, root, act.size, act.width, act.limit, act.mode == "Window") ||
			   !wp_check_refill(t, f, state, .Idle, step, act.op) {return}
			continue
		}
		adv: Adv
		handled: bool
		if act.op == "Reopen" {
			f.now = act.at
			adv, handled = wp_rebuild(t, f)
		} else {
			adv, handled = wp_apply_refill(f, act)
		}
		if !testing.expectf(t, handled, "%s step %d %s has no native action", path, step, act.op) ||
		   !wp_check_refill(t, f, state, adv, step, act.op) {return}
	}
}

@(private = "file")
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
	p := wp_proposal(f, line, {id = line.engine.revision + 1, op = .Stop_Confirmed, key = key})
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

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_refill_witness :: proc(t: ^testing.T) {
		watchproof_refill_witness_case(t)
	}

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
}
