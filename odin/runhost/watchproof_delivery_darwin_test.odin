#+build darwin
#+test
package runhost

import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:fmt"
import "core:log"
import "core:time"
import "core:sys/posix"
import "core:testing"
import ad "../adapter"
import fp "../flowplan"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import wp "../../tests/watchproof/witness"
import q "../../vendor/raven/quint-odin"

@(private = "file")
DELIVERY_BOOT :: [16]u8{0 = 9}
@(private = "file")
DELIVERY_PROMPT :: "continue the offline fixture"

@(private = "file")
Delivery_Fixture :: struct {
	s: ^Session,
	out: Report,
	plan: wp.Plan,
	source: [2048]u8,
	readback: [2][2]rs.Workspace,
	now: u64,
	cancel: bool,
}

@(private = "file")
delivery_time :: proc(f: ^Delivery_Fixture) -> u64 {
	return intrinsics.atomic_load_explicit(&f.now, .Acquire)
}
@(private = "file")
delivery_set_time :: proc(f: ^Delivery_Fixture, now: u64) {
	intrinsics.atomic_store_explicit(&f.now, now, .Release)
}
@(private = "file")
delivery_now :: proc(ctx: rawptr) -> (u64, bool) {return delivery_time((^Delivery_Fixture)(ctx)), true}
@(private = "file")
delivery_boot :: proc(_: rawptr) -> ([16]u8, bool) {return DELIVERY_BOOT, true}
@(private = "file")
delivery_cancel :: proc(ctx: rawptr) -> bool {return (^Delivery_Fixture)(ctx).cancel}

@(private = "file")
delivery_root :: proc(t: ^testing.T, name: ^[posix.PATH_MAX + 1]u8) -> string {
	parent := os.get_env_alloc("NOKO_WATCHPROOF_SCRATCH", context.allocator)
	defer delete(parent)
	suffix :: "/watchproof-delivery-XXXXXX"
	if !testing.expect(t, len(parent) > 0 && parent[0] == '/' &&
	                   len(parent) < len(name^) - len(suffix), "set NOKO_WATCHPROOF_SCRATCH") {return ""}
	n := copy(name[:], parent)
	n += copy(name[n:], suffix)
	if !testing.expect(t, posix.mkdtemp(raw_data(name[:])) != nil) {return ""}
	return string(name[:n])
}

@(private = "file")
delivery_close :: proc(t: ^testing.T, f: ^Delivery_Fixture) {
	if f.s != nil {
		watch_release(f.s)
		f.s.plan = nil // borrowed from f.plan
		testing.expect(t, cleanup_session(f.s), "delivery fixture cleanup")
	}
	wp.close_plan(&f.plan)
	free(f)
}

@(private = "file")
delivery_open :: proc(t: ^testing.T, f: ^Delivery_Fixture, root: string, grant: fr.Grant = {},
                       capped: bool = false) -> bool {
	a := context.allocator
	source, shaped := wp.plan_source(f.source[:], 3, 2, false)
	if !testing.expect(t, shaped) {return false}
	if capped {
		with_limit, replaced := strings.replace_all(string(source), `"nodeId":"work"}`,
		                                       `"nodeId":"work","timeoutMs":8000}`, context.temp_allocator)
		if !testing.expect(t, replaced && len(with_limit) <= len(f.source)) {
			return false
		}
		n := copy(f.source[:], with_limit)
		source = f.source[:n]
	}
	if !testing.expect(t, wp.open_normal_plan(&f.plan, source, a)) {return false}
	s, err := new(Session, a)
	if !testing.expect(t, err == nil) {return false}
	f.s = s
	s.a, s.out, s.root_fd, s.host_fd, s.lock_fd = a, &f.out, -1, -1, -1
	s.platform = {ctx = f, now_ms = delivery_now, boot_uuid = delivery_boot, signalled = delivery_cancel}
	s.req = {op = .Run, verb = "run", root = root, run_id = 7}
	if grant != {} {
		s.req.grant, s.req.has_grant, s.req.watch_grant, s.req.watch_trusted = grant, true, true, true
	}
	s.source, s.plan = source, f.plan.plan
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
	grant_digest := sha256(transmute([]u8)string("offline delivery fixture"))
	if grant != {} {
		valid: bool
		grant_digest, valid = watch_plan_grant(f.plan.plan, grant, true)
		if !testing.expect(t, valid) {return false}
		policy.strategy = .Rerun
	}
	h := rs.Header{
		identity = {run_id = s.req.run_id, definition = sha256(source)},
		limit = 6, deadline_ms = 20_000, monitored = true, stall_ms = policy.stall_ms, watch = .Normal,
	}
	sum, known := fp.summary(&f.plan.typed)
	if !testing.expect(t, known) {return false}
	manifest := st.Watch_Manifest{
		mode = h.watch, route = .Codex, strategy = st.Watch_Strategy(policy.strategy),
		run_id = h.identity.run_id, deadline_ms = h.deadline_ms, root_limit = h.limit,
		revision_limit = rs.MAX_REVISION, compiler = sum.revision, instance = sum.instance,
		source = h.identity.definition, grant = grant_digest,
		policy = rc.policy_digest(policy), check_ms = policy.check_ms, stall_ms = policy.stall_ms,
		grace_ms = policy.grace_ms, final_limit = policy.final_limit,
		max_nudges = policy.max_nudges, max_replacements = policy.max_replacements,
		prompt = ref_of(transmute([]u8)string(DELIVERY_PROMPT)),
	}
	bytes, anchor, encoded := st.watch_manifest_encode(manifest)
	h.identity.policy = watch_binding_policy(h, DELIVERY_BOOT, anchor)
	binding, sealed := build_watch_binding(h, DELIVERY_BOOT, anchor)
	if !testing.expect(t, encoded && sealed) {return false}
	s.identity = h.identity
	if !testing.expect_value(t, acquire_owner(s).reason, st.Reason.None) {return false}
	id := id_hex(s.req.run_id)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], id[:])
	host, made := make_host_dir(s.root_fd, string(name[:]))
	if !testing.expect_value(t, made, st.Reason.None) {return false}
	s.host_fd = host
	s.watch.input = {header = h, manifest = manifest, policy = policy}
	copy(s.watch.input.text[:], DELIVERY_PROMPT)
	watch_set_binding(s, DELIVERY_BOOT, binding, anchor, f.plan.plan)
	if !testing.expect_value(t, watch_stage_input(host, device, binding[:], bytes[:], DELIVERY_PROMPT), st.Reason.None) ||
	   !testing.expect_value(t, write_immutable(host, "source", source, device), st.Reason.None) ||
	   !testing.expect_value(t, write_immutable(host, "binding", binding[:], device), st.Reason.None) {return false}
	result, stamp := st.create_watch(&s.owner, s.token, h, s.binding, s.ws_a)
	if !testing.expect_value(t, result.status.reason, st.Reason.None) {return false}
	s.head, s.scratch, s.stamp = s.ws_a, s.ws_b, stamp
	return testing.expect_value(t, publish_receipt(s), st.Reason.None)
}

@(private = "file")
delivery_advance :: proc(f: ^Delivery_Fixture, op: rs.Operation, key: rs.Key = {},
                         outcome: rs.Outcome = .None, p: Watch_Proposal = {}) -> Adv {
	sample, lost := current_sample(f.s)
	return watch_advance(f.s, sample, {event = {op = op, key = key, outcome = outcome}}, lost, p)
}

@(private = "file")
delivery_keyed :: proc(f: ^Delivery_Fixture, line: ^Watch_Lineage, op: rc.Op) -> Watch_Proposal {
	req := rc.Request{id = line.engine.revision + 1, op = op, key = line.key}
	if op != .Claim && op != .Tick && op != .Nudge_Result && line.engine.attempt_n != 0 {
		req.seq = line.engine.attempts[line.engine.attempt_n - 1].last_seq + 1
	}
	p := Watch_Proposal{input = {sample = {now_ms = delivery_time(f)}, route = f.s.watch.current.route, request = req}}
	p.input.session.state = line.session
	if line.session == .Live_Conversational {p.input.session.bound = line.epoch}
	return p
}

@(private = "file")
delivery_started :: proc(t: ^testing.T, f: ^Delivery_Fixture) -> (rs.Key, bool) {
	s := f.s
	delivery_set_time(f, 1)
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return {}, false}
	seed := rs.active_view(s.head)[0].key
	delivery_set_time(f, 2)
	if !testing.expect_value(t, delivery_advance(f, .Dispatch, seed), Adv.Committed) {return {}, false}
	delivery_set_time(f, 3)
	if !testing.expect_value(t, delivery_advance(f, .Complete, seed, .Success), Adv.Committed) {return {}, false}
	delivery_set_time(f, 4)
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return {}, false}
	key := rs.active_view(s.head)[0].key
	line := watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil) {return {}, false}
	_, text, valid := watch_input(s, key)
	if !testing.expect(t, valid) {return {}, false}

	delivery_set_time(f, 5)
	claim := delivery_keyed(f, line, .Claim)
	claim.input.assembly = ref_of(transmute([]u8)text)
	req := &claim.input.request
	req.input_rev, req.final_bytes = input_revision(text), u64(len(text))
	req.auth = watch_auth(s.watch.current.route, s.head.revision, s.header.limit, req^, key, req.input_rev)
	if !testing.expect_value(t, delivery_advance(f, .Dispatch, key, p = claim), Adv.Committed) {return {}, false}
	entry, found := watch_active(s.head, key)
	if !testing.expect(t, found) {return {}, false}
	epoch := entry.dispatch_revision
	s.slots[0].env = {key = key, owner_token = s.token, dispatch_revision = epoch, slot_generation = epoch}
	right := &s.slots[0].right
	right^ = {key = key, owner_token = s.token, dispatch_revision = epoch, slot_generation = epoch, present = true}
	if !testing.expect(t, consume_start(right, {
		live_key = key, has_live = found, dispatch_revision = epoch, owner_ok = watch_owner_ok(s),
		has_authority = true, remaining_ok = true, clock_ok = true,
	})) {return {}, false}
	live := &s.watch.live[0]
	live.token = 41
	live.expiry = 8005
	live.ingress = {owner = s.token, dispatch_revision = epoch}
	ring_reset(&live.ring, epoch, key)
	watch_start_sink(&live.ring, live.token)
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && ring_started(&live.ring, live.token)) {return {}, false}

	delivery_set_time(f, 6)
	start := delivery_keyed(f, line, .Start)
	if !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = start), Adv.Committed) {return {}, false}
	live.started = true
	return key, true
}

@(private = "file")
delivery_heartbeat :: proc(t: ^testing.T, f: ^Delivery_Fixture, key: rs.Key, binding: ad.Codex_Steer_Binding) -> bool {
	live := &f.s.watch.live[0]
	watch_observe(live, binding)
	bound, notice, watermark := watch_binding_live(live)
	if !testing.expect(t, bound == binding && notice == .Live_Conversational && watermark == 0) {return false}
	line := watch_line(f.s.watch.current, key.ticket)
	if !testing.expect(t, line != nil) {return false}
	heartbeat := delivery_keyed(f, line, .Heartbeat)
	heartbeat.input.session = {state = notice, bound = line.epoch}
	if !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = heartbeat), Adv.Committed) {return false}
	live.session = notice
	line = watch_line(f.s.watch.current, key.ticket)
	return testing.expect(t, line != nil && line.sequence == 0 && line.engine.revision == 4 &&
	                      line.engine.attempts[0].last_progress_ms == 6 &&
	                      line.engine.attempts[0].last_heartbeat_ms == delivery_time(f))
}

@(private = "file")
delivery_tick :: proc(f: ^Delivery_Fixture, line: ^Watch_Lineage) -> (Watch_Proposal, rc.Result) {
	p := delivery_keyed(f, line, .Tick)
	p.input.request.key = {}
	if line.session == .Live_Conversational {
		p.input.request.auth = watch_auth(p.input.route, f.s.head.revision, f.s.header.limit, p.input.request,
		                                 line.key, line.engine.attempts[0].input_rev)
	}
	return p, rc.replay_watch_input(&line.engine, &f.s.watch.current.next, f.s.head, p.input)
}

@(private = "file")
delivery_read :: proc(f: ^Delivery_Fixture, fold: ^Watch_Fold, pair: ^[2]rs.Workspace, rebuild: bool) ->
	(^rs.Workspace, st.Stamp, st.Status) {
	s := f.s
	w := s.watch
	_, anchor, encoded := st.watch_manifest_encode(w.input.manifest)
	if !encoded {return nil, {}, {reason = .Invalid}}
	fold^ = {}
	fold.reader = {dir = s.host_fd, device = s.device, previous = anchor}
	fold.plan, fold.route, fold.policy = s.binding.plan, w.current.route, w.input.policy
	fold.budget = {limit = s.header.limit, replacement_cap = w.input.policy.max_replacements}
	if rebuild {
		return st.rebuild_watch(&s.owner, s.token, s.header, s.binding, &pair[0], &pair[1],
		                        result_reader, &s.result_ctx, watch_fold_record, fold)
	}
	return st.replay_watch(&s.owner, s.token, s.header, s.binding, &pair[0], &pair[1],
	                       result_reader, &s.result_ctx, watch_fold_record, fold)
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_delivery_collection_gap :: proc(t: ^testing.T) {
		name: [posix.PATH_MAX + 1]u8
		root := delivery_root(t, &name)
		if root == "" {return}
		defer testing.expect(t, os.remove_all(root) == nil)
		f, err := new(Delivery_Fixture)
		if !testing.expect(t, err == nil) {return}
		defer delivery_close(t, f)
		if !delivery_open(t, f, root) {return}
		key, started := delivery_started(t, f)
		if !started {return}
		s := f.s
		live := &s.watch.live[0]
		line := watch_line(s.watch.current, key.ticket)
		if !testing.expect(t, line != nil) {return}
		packet := Ring_Entry{
			kind = .Output, generation = line.epoch, key = key, seq = 2, text_len = 1,
			watch_stamp = {s.token, live.token, line.epoch},
		}
		if !testing.expect(t, ring_push(&live.ring, packet)) ||
		   !testing.expect(t, !watch_collect_output(s, 0, line, max(u64)), "collection rejected forward gap") ||
		   !testing.expect(t, live.producer_seq == 0 && live.pending_progress == 0 && line.sequence == 0) {return}
		before := s.stamp
		delivery_set_time(f, 14)
		if !testing.expect_value(t, delivery_advance(f, .Complete, key, .Lost), Adv.Committed) {return}
		testing.expect(t, s.stamp.revision == before.revision + 1 && s.stamp.digest != before.digest &&
		                  s.head.terminal.cause == .Ambiguous && watch_frozen_outstanding(s, key) &&
		                  s.watch.current.budget.nudges == 0 && s.watch.suffix.count == 0)
	}

	@(test)
	watchproof_delivery_durable_prefixes :: proc(t: ^testing.T) {
		for branch in 0 ..< 3 {
			name: [posix.PATH_MAX + 1]u8
			root := delivery_root(t, &name)
			if root == "" {return}
			defer testing.expect(t, os.remove_all(root) == nil)
			f, err := new(Delivery_Fixture)
			if !testing.expect(t, err == nil) {return}
			defer delivery_close(t, f)
			if !delivery_open(t, f, root) {return}
			key, started := delivery_started(t, f)
			if !started {return}
			delivery_set_time(f, 10)
			if !delivery_heartbeat(t, f, key, 17) {return}
			s := f.s
			w := s.watch
			line := watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil) {return}
			delivery_set_time(f, 2006)
			p, tick := delivery_tick(f, line)
			if !testing.expect(t, tick.committed && tick.effect.kind == .Send_Nudge) {return}
			command := rs.Command{event = {op = .Watch_Meta, key = key}}
			decision := watch_scheduler_prepare(s, p.input.sample, command)
			if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
			previous := s.stamp
			selection: Watch_Selection
			if !testing.expect_value(t, watch_prepare_delta(w.current, w.provisional, s.head, s.scratch,
			                          previous, decision.record, p, &selection), st.Reason.None) ||
			   !testing.expect(t, s.stamp == previous && w.current.budget.nudges == 0 &&
			                   w.provisional.budget.nudges == 1 && selection.attachment != {}) {return}

			// A valid-looking row with an unrelated attachment cannot
			// authorize the staged decision or visit the prospective row.
			rejected := selection
			if !testing.expect(t, previous.digest != selection.attachment &&
			                   !watch_candidate_row(&rejected, previous.digest, {}, previous.digest, decision.record) &&
			                   !rejected.visited && s.stamp == previous) {return}
			want_charge: u32
			switch branch {
			case 0: // The staged file is unreachable from the durable predecessor.
			case 1:
				if !testing.expect_value(t, watch_append(s, p.input.sample, command, decision, p), Adv.Committed) {return}
				want_charge = 1
			case 2:
				// Cancellation during selection must discard the already synced candidate.
				f.cancel = true
				if !testing.expect_value(t, watch_append(s, p.input.sample, command, decision, p), Adv.Committed) ||
				   !testing.expect_value(t, s.head.terminal.cause, rs.Cause.Cancelled) {return}
				f.cancel = false
			}
			selected := s.stamp
			if !testing.expect(t, selected.revision == previous.revision + u64(branch != 0) &&
			                   (selected.digest == previous.digest) == (branch == 0)) {return}
			pair := &f.readback[0]
			for _ in 0 ..< 2 {
				head, stamp, status := delivery_read(f, w.provisional, pair, false)
				if !testing.expect(t, status.reason == .None && head != nil) ||
				   !testing.expect(t, stamp.identity == selected.identity && stamp.revision == selected.revision &&
				                   stamp.digest == selected.digest && head^ == s.head^ &&
				                   w.provisional.lines == w.current.lines &&
				                   w.provisional.reader.previous == w.current.reader.previous &&
				                   w.provisional.budget == w.current.budget &&
				                   w.provisional.budget.nudges == want_charge &&
				                   w.live[0].mail.command.ordinal == 0) {return}
			}

			for &pair_in in f.readback {
				workspaces := &pair_in
				stale := s.stamp
				head, stamp, status := delivery_read(f, w.provisional, workspaces, true)
				if !testing.expect(t, status.reason == .None && head != nil && stamp.cursor != stale.cursor &&
				                   stamp.revision == stale.revision && stamp.digest == stale.digest &&
				                   stamp.identity == stale.identity) {return}
				// Installed workspaces borrow the independently owned pair.
				s.head, s.stamp = head, stamp
				s.scratch = &workspaces[1] if head == &workspaces[0] else &workspaces[0]
				w.current, w.provisional = w.provisional, w.current
				refused, _ := st.recover_watch(&s.owner, s.token, stale, head, s.binding, {now_ms = delivery_time(f)},
				                               {}, s.scratch, {})
				if !testing.expect_value(t, refused.status.reason, st.Reason.Stale) {return}
				if !is_terminal(s) {
					if !testing.expect_value(t, watch_recover(s, {now_ms = delivery_time(f)}, false), Adv.Committed) ||
					   !testing.expect_value(t, s.head.terminal.cause, rs.Cause.Ambiguous) {return}
				}
				if !testing.expect(t, w.current.budget.nudges == want_charge && w.live[0].mail.command.ordinal == 0) {return}
			}
		}
	}

	@(test)
	watchproof_delivery_mail_deadlines :: proc(t: ^testing.T) {
		// Missing receipt before and after the one take, followed by the
		// three definite/unknown callback cases with intervening output.
		for scenario in 0 ..< 5 {
			name: [posix.PATH_MAX + 1]u8
			root := delivery_root(t, &name)
			if root == "" {return}
			defer testing.expect(t, os.remove_all(root) == nil)
			f, err := new(Delivery_Fixture)
			if !testing.expect(t, err == nil) {return}
			defer delivery_close(t, f)
			if !delivery_open(t, f, root) {return}
			key, started := delivery_started(t, f)
			if !started {return}
			s := f.s
			w := s.watch
			live := &w.live[0]
			binding := ad.Codex_Steer_Binding(17)
			delivery_set_time(f, 10)
			if !delivery_heartbeat(t, f, key, binding) {return}
			line := watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil) {return}
			delivery_set_time(f, 2006)
			p, tick := delivery_tick(f, line)
			if !testing.expect(t, tick.committed && tick.effect.kind == .Send_Nudge) ||
			   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = p), Adv.Committed) {return}
			line = watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil && line.pending == tick.effect.ordinal && w.current.budget.nudges == 1) {return}
			ordinal := tick.effect.ordinal
			due := min(watch_add_ms(delivery_time(f), w.input.policy.grace_ms), live.expiry)
			if !testing.expect(t, due == 4006 && watch_send(&live.mail, {binding, ordinal, due, DELIVERY_PROMPT}, live.producer_seq)) {return}
			live.nudge, live.due_ms = ordinal, due
			_, wrong := watch_command(live, binding + 1)
			if !testing.expect(t, !wrong) {return}
			if scenario != 0 {
				command, first := watch_command(live, binding)
				_, second := watch_command(live, binding)
				if !testing.expect(t, first && !second && command.ordinal == ordinal &&
				                   command.deadline_ms == due, "one take of the selected command") {return}
			}
			callbacks := [?]ad.Codex_Steer_Result{.Delivered, .Failed, .Unknown}
			wants := [?]rc.Nudge_Result{.Failed, .Unknown, .Delivered, .Failed, .Unknown}
			delivery_set_time(f, due)
			if scenario >= 2 {
				delivery_set_time(f, 2007)
				watch_output(live, live.token, .Output, 1)
				watch_delivery(live, binding + 1, ordinal, .Unknown)
				watch_delivery(live, binding, ordinal + 1, .Unknown)
				wrong, _ := watch_result(live, ordinal, false)
				if !testing.expect_value(t, wrong, rc.Nudge_Result.None) {return}
				watch_delivery(live, binding, ordinal, callbacks[scenario - 2])
				watch_delivery(live, binding, ordinal, .Delivered)
				_, watermark := watch_result(live, ordinal, false)
				if !testing.expect(t, watermark == 1 && watch_collect_output(s, 0, line, watermark) &&
				                   live.pending_progress == 1 && line.sequence == 0) {return}
				progress := delivery_keyed(f, line, .Progress)
				progress.sequence = live.pending_progress
				progress.input.request.progress = .Output
				progress.input.producer_first, progress.input.producer_count = 1, 1
				if !testing.expect_value(t, delivery_advance(f, .Progress, key, p = progress), Adv.Committed) {return}
				live.pending_progress = 0
				line = watch_line(w.current, key.ticket)
				if !testing.expect(t, line != nil && line.sequence == watermark &&
				                   line.engine.nudges[0][0].state == .Answered &&
				                   !watch_delivery_resolved(live, line, 0)) {return}
				delivery_set_time(f, 2008)
			}
			result, watermark := watch_result(live, ordinal, delivery_time(f) >= due)
			if !testing.expect(t, result == wants[scenario] && watermark == live.producer_seq) {return}
			settle := delivery_keyed(f, line, .Nudge_Result)
			settle.input.request.ordinal, settle.input.request.nudge = ordinal, result
			decision := rc.replay_watch_input(&line.engine, &w.current.next, s.head, settle.input)
			want_status := rc.Status.Applied
			if result == .Unknown {want_status = .Latched} else if scenario >= 2 {want_status = .Superseded}
			if !testing.expect(t, decision.committed && decision.status == want_status) ||
			   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = settle), Adv.Committed) {return}
			watch_delivery_clear(&live.mail)
			live.nudge, live.due_ms = 0, 0
			live.delivery_unknown = result == .Unknown
			line = watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil && line.pending == 0 && w.current.budget.nudges == 1 &&
			                   watch_delivery_resolved(live, line, 0) == (result != .Unknown)) {return}
			receipts := 0
			for receipt in line.engine.receipts[:line.engine.receipt_n] {
				if receipt.intent.op == .Nudge_Result {
					receipts += 1
					testing.expect(t, receipt.intent.ordinal == ordinal && receipt.intent.nudge == result)
				}
			}
			testing.expect_value(t, receipts, 1)
		}
	}
}

@(private = "file")
DELIVERY_PEER :: `import json
import os
from pathlib import Path
import signal
import sys

root = Path(__file__).resolve().parent

def mark(name):
    (root / name).touch(mode=0o600, exist_ok=False)

def receive(method):
    line = sys.stdin.readline(65537)
    assert line.endswith("\n") and len(line) <= 65536
    msg = json.loads(line)
    assert msg["method"] == method
    if method == "initialized":
        assert "id" not in msg
    else:
        assert type(msg["id"]) is int
    return msg

def send(msg):
    print(json.dumps(msg, separators=(",", ":")), flush=True)

def result(request, value):
    send({"id": request["id"], "result": value})

def main():
    mark("Exec")
    if sys.argv[3:] != ["app-server"]:
        mark("Bad_Args")
        return 80
    model, mode = sys.argv[1:3]
    work = root / "work"
    if Path.cwd() != work or not private_dir(work):
        mark("Bad_Workdir")
        return 80
    # The launcher injects HOME and CODEX_HOME. The shell, Python locale
    # initialization and Darwin may supply their own bookkeeping entries.
    env = os.environ
    home = Path(env.get("HOME", ""))
    allowed = {"HOME", "CODEX_HOME", "PWD", "SHLVL", "_", "LC_CTYPE",
               "__CF_USER_TEXT_ENCODING"}
    if (set(env) - allowed or not home.is_absolute() or home.parent != work / "home"
            or not env.get("HOME") == env.get("CODEX_HOME") == str(home) or home.resolve() != home
            or not private_dir(home.parent) or not private_dir(home)):
        mark("Bad_Environment")
        return 80
    mark("Inputs")
    init = receive("initialize")
    assert init["params"]["clientInfo"]["name"] == "miko"
    mark("Initialize")
    if mode == "malformed":
        result(init, {"codexHome": []})
        mark("Malformed")
        if sys.stdin.readline(65537):
            mark("Initialized")
        return
    result(init, {"codexHome": str(home)})
    receive("initialized")
    mark("Initialized")
    thread_id, turn_id = f"thread-{os.getpid()}", f"turn-{os.getpid()}"
    thread = receive("thread/start")
    config = thread["params"]
    assert config["cwd"] == str(work) and config["model"] == model
    assert config["ephemeral"] is True
    assert config["sandbox"] == "read-only" and config["approvalPolicy"] == "never"
    assert config["config"]["web_search"] == "disabled" and config["config"]["mcp_servers"] == {}
    result(thread, {"thread": {"id": thread_id}, "sandbox": "read-only",
                    "approvalPolicy": "never"})
    mark("Thread")
    turn = receive("turn/start")
    config = turn["params"]
    assert config["threadId"] == thread_id and config["model"] == model and config["effort"] == "medium"
    assert len(config["input"]) == 1 and config["input"][0]["type"] == "text"
    result(turn, {"turn": {"id": turn_id, "status": "inProgress"}})
    mark("Turn")
    interrupt = receive("turn/interrupt")
    assert interrupt["params"] == {"threadId": thread_id, "turnId": turn_id}
    mark("Interrupt")
    # Miko closes stdin then immediately requests termination. During this
    # last exchange finish reading the actual EOF before exiting. The alarm
    # still bounds the wait and a missing EOF leaves the test incomplete.
    signal.signal(signal.SIGTERM, lambda *_: None)
    result(interrupt, {})
    mark("Ack")
    send({"method": "turn/completed", "params": {"threadId": thread_id,
          "turn": {"id": turn_id, "status": "interrupted"}}})
    mark("Terminal")
    assert sys.stdin.readline(65537) == ""
    mark("Eof")

def private_dir(path):
    try:
        info = path.stat()
        return path.is_dir() and info.st_uid == os.geteuid() and info.st_mode & 0o777 == 0o700
    except OSError:
        return False

signal.alarm(9)
try:
    status = main()
except Exception:
    mark("Rejected")
    sys.exit(80)
sys.exit(status)
`

@(private = "file")
Delivery_Peer_Flag :: enum {
	Wrapper, Exec, Bad_Args, Bad_Workdir, Bad_Environment, Inputs, Initialize, Malformed,
	Initialized, Thread, Turn, Interrupt, Ack, Terminal, Eof, Rejected,
}
@(private = "file")
Delivery_Peer_Flags :: bit_set[Delivery_Peer_Flag]

@(private = "file")
DELIVERY_ACTIVE_FLAGS :: Delivery_Peer_Flags{.Wrapper, .Exec, .Inputs, .Initialize, .Initialized, .Thread, .Turn}

@(private = "file")
delivery_peer_flags :: proc(root: string) -> (flags: Delivery_Peer_Flags) {
	for flag in Delivery_Peer_Flag {
		if os.exists(fmt.tprintf("%s/%v", root, flag)) {flags += {flag}}
	}
	return
}

@(private = "file")
delivery_physical_root :: proc(t: ^testing.T, name: ^[posix.PATH_MAX + 1]u8) -> string {
	tmp := os.get_env_alloc("TMPDIR", context.allocator)
	defer delete(tmp)
	tmp_buf, resolved: [posix.PATH_MAX]u8
	if !testing.expect(t, len(tmp) > 0 && tmp[0] == '/' && len(tmp) < len(tmp_buf), "set private TMPDIR") {
		return ""
	}
	copy(tmp_buf[:], tmp)
	canonical := posix.realpath(cstring(raw_data(tmp_buf[:])), raw_data(resolved[:]))
	scratch := os.get_env_alloc("NOKO_WATCHPROOF_SCRATCH", context.allocator)
	defer delete(scratch)
	if !testing.expect(t, canonical != nil && dir_owned_ok(string(canonical), true) &&
	                   (scratch == string(canonical) || has_dir_prefix(scratch, string(canonical))) &&
	                   dir_owned_ok(scratch, true), "watchproof scratch must be private and canonical under TMPDIR") {
		return ""
	}
	root := delivery_root(t, name)
	if root != "" && !delivery_check_mode(t, root, 0o040700) {
		testing.expect(t, os.remove_all(root) == nil)
		return ""
	}
	return root
}

@(private = "file")
delivery_check_mode :: proc(t: ^testing.T, path: string, expected: u32) -> bool {
	_, _, _, _, uid, mode, ok := launch_file_meta(path)
	return testing.expect(t, canonical_path_ok(path) && ok && uid == u32(posix.geteuid()) &&
	                      mode == expected, "fixture path must be canonical and have the required owner and mode")
}

@(private = "file")
delivery_private_dir :: proc(t: ^testing.T, path: cstring) -> bool {
	return testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK,
	                      "create private delivery directory") && delivery_check_mode(t, string(path), 0o040700)
}

@(private = "file")
delivery_codesign :: proc(t: ^testing.T, root: string, command: []string, stage: string) -> bool {
	env := [2]string{fmt.tprintf("HOME=%s", root), "PATH=/usr/bin:/bin"}
	state, stdout, stderr, err := os.process_exec({command = command, env = env[:], working_dir = root}, context.allocator)
	defer delete(stdout)
	defer delete(stderr)
	return testing.expectf(t, err == nil && state.success, "fixture signature %s failed (exit=%d)", stage, state.exit_code)
}

@(private = "file")
delivery_grant :: proc(t: ^testing.T, root: string, malformed: bool) -> (fr.Grant, bool) {
	// The grant borrows fixture strings until the pool is joined.
	exe, work := fmt.tprintf("%s/peer", root), fmt.ctprintf("%s/work", root)
	home := fmt.ctprintf("%s/home", work)
	python := os.get_env_alloc("NOKO_WATCHPROOF_PYTHON", context.allocator)
	defer delete(python)
	if !testing.expect(t, canonical_path_ok(python) && python != "/usr/bin/python3" &&
	                   !strings.has_prefix(python, "/Library/Developer/CommandLineTools/") &&
	                   !strings.has_prefix(python, "/Applications/Xcode"),
	                   "set NOKO_WATCHPROOF_PYTHON to the resolved project sys.executable") {
		return {}, false
	}
	quoted, _ := strings.replace_all(python, "'", "'\"'\"'", context.temp_allocator)
	if !testing.expect(t, len(quoted) != 0) {return {}, false}
	model := fmt.tprintf("fixture-%d", posix.getpid())
	mode := "malformed" if malformed else "valid"
	// Shell parameter expansion contains braces and a percent sign, which
	// fmt would parse as directives inside the format string.
	marker :: "${0%/*}/Wrapper"
	wrapper := fmt.tprintf(`#!/bin/sh
umask 077
set -C
: > "%s" || exit 80
exec '%s' -IB "$0.py" %s %s "$@"
`, marker, quoted, model, mode)
	if !testing.expect(t, strings.contains(wrapper, marker) && strings.contains(wrapper, quoted) &&
	                   strings.contains(wrapper, model), "preserve peer launch arguments") {return {}, false}
	source := fmt.tprintf("%s.py", exe)
	if !delivery_private_dir(t, work) || !delivery_private_dir(t, home) ||
	   !testing.expect(t, os.write_entire_file_from_string(exe, wrapper, {.Read_User, .Write_User, .Execute_User}) == nil) ||
	   !testing.expect(t, os.write_entire_file_from_string(source, DELIVERY_PEER, {.Read_User, .Write_User}) == nil) ||
	   !delivery_check_mode(t, source, 0o100600) ||
	   !delivery_codesign(t, root, {"/usr/bin/codesign", "--verify", "--strict", python}, "interpreter verification") ||
	   !delivery_codesign(t, root, {"/usr/bin/codesign", "--sign", "-", "--timestamp=none", exe}, "wrapper signing") ||
	   !delivery_codesign(t, root, {"/usr/bin/codesign", "--verify", "--strict", exe}, "wrapper verification") ||
	   !delivery_check_mode(t, exe, 0o100700) {return {}, false}
	return fr.watch_codex_grant(exe, string(work), string(home), model, true, true)
}

@(private = "file")
delivery_projection :: proc(s: ^Session, job: ^fr.Job, joined: Watch_Joined, live: ^Watch_Live) -> rp.Mapped {
	scalars := rp.job_scalars(job.scalars)
	mapped := rp.map_outcome(scalars)
	watch_project_interruption(s, job, joined, live, false, &scalars, &mapped)
	return mapped
}

@(private = "file")
Delivery_Join_Case :: enum {Replace, Expire, Freeze, Uncapped, Malformed, Grant_Refusals, Expired_Worker}

@(private = "file")
delivery_report_peer_failure :: proc(t: ^testing.T, root: string, s: ^Session, job: ^fr.Job, phase: string) {
	ready := fr.effect_job_ready(job)
	stop := fr.job_stop_source(job)
	flags := delivery_peer_flags(root)
	active := ring_started(&s.watch.live[0].ring, s.watch.live[0].token)
	start_selected := s.watch.live[0].started
	binding_selected := s.watch.live[0].session == .Live_Conversational
	if ready {
		fr.effect_pool_join(s.pool, job)
		s.slots[0] = {}
	}
	nonlaunch := ready && job.nonlaunch
	status := job.status if ready else fr.Status.Internal
	scalars := job.scalars if ready else fr.Job_Scalars{}
	window_drive_close_pool(s)
	testing.expectf(t, false, "offline peer wait=%s milestones=%v ready=%v nonlaunch=%v stop=%v status=%v scalars=%v " +
	                "ring_active=%v start_selected=%v binding_selected=%v pool_closed=true",
	                phase, flags, ready, nonlaunch, stop, status, scalars, active, start_selected, binding_selected)
}

@(private = "file")
delivery_expired_worker :: proc(t: ^testing.T, f: ^Delivery_Fixture, root: string, key: rs.Key) {
	s := f.s
	kind, input, valid := watch_input(s, key)
	if !testing.expect(t, valid && kind == .Agent && watch_grant_matches(s)) {return}
	effect := fr.Effect{
		ticket = key.ticket, kind = kind, input = input, access = effect_access(s.rule, s.plan, key.ticket.step),
		step_id = fr.plan_step_id(s.plan, key.ticket.step), node_id = fr.plan_node_id(s.plan, key.ticket.step),
	}
	// Exercise the worker's own entry check at equality, independently of
	// the coordinator's earlier Dispatch time check.
	delivery_set_time(f, s.header.start_ms + s.header.deadline_ms)
	job, started := fr.effect_pool_begin(s.pool, effect, &s.grant)
	if !testing.expect(t, started && job != nil, "create the expired pool worker") {return}
	limit := time.tick_now()
	for !fr.effect_job_ready(job) && time.tick_since(limit) < 3 * time.Second {time.sleep(time.Millisecond)}
	if !fr.effect_job_ready(job) {
		delivery_report_peer_failure(t, root, s, job, "expired worker")
		return
	}
	fr.effect_pool_join(s.pool, job)
	testing.expect(t, job.step_timeout_ms == 8000 && job.status == .Timed_Out && job.nonlaunch &&
	                  fr.job_stop_source(job) == .None && fr.job_token(job) == 0 &&
	                  !job.scalars.turn_ran && delivery_peer_flags(root) == {},
	                  "worker expiry precedes wrapper execution")
}

@(private = "file")
delivery_refuse_grants :: proc(t: ^testing.T, root: string, s: ^Session, key: rs.Key) {
	grant := s.grant
	alternative := fmt.ctprintf("%s/substitute", grant.working_dir)
	if !delivery_private_dir(t, alternative) {return}
	before := s.stamp
	for variant in ([4]string{"equal", "inverted", "substituted", "untrusted"}) {
		s.grant, s.req.watch_trusted = grant, true
		switch variant {
		case "equal": s.grant.home = grant.working_dir
		case "inverted": s.grant.home, s.grant.working_dir = grant.working_dir, grant.home
		case "substituted":
			s.grant.home = string(alternative)
			digest, valid := watch_plan_grant(s.plan, s.grant, true)
			if !testing.expect(t, valid && digest != s.watch.input.manifest.grant) {return}
		case "untrusted": s.req.watch_trusted = false
		}
		if !testing.expect(t, !watch_dispatch(s, key) && s.stamp == before && !s.slots[0].in_use &&
		                   s.slots[0].job == nil && s.pool.last_token == 0 &&
		                   delivery_peer_flags(root) == {}, variant) {return}
	}
}

@(private = "file")
delivery_joined_case :: proc(t: ^testing.T, scenario: Delivery_Join_Case) {
	name: [posix.PATH_MAX + 1]u8
	root := delivery_physical_root(t, &name)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	store := fmt.ctprintf("%s/store", root)
	if !delivery_private_dir(t, store) {return}
	grant, valid := delivery_grant(t, root, scenario == .Malformed)
	if !testing.expect(t, valid) {return}
	f, err := new(Delivery_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer delivery_close(t, f)
	capped := scenario != .Uncapped
	if !delivery_open(t, f, string(store), grant, capped) {return}
	s := f.s
	// lifetime: the enclosing test owns f, the grant and the ring through pool close.
	// Runner remaining time and job drain use Host.now_ms. Use the production
	// wiring so both it and Host.sample read the same logical clock.
	if !testing.expect(t, window_drive_open_pool(s), "open the production Watch effect pool") {return}
	watch_copy_step_limits(s, &f.plan.typed)
	delivery_set_time(f, 1)
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return}
	delivery_set_time(f, 2)
	if !testing.expect(t, watch_dispatch(s, rs.active_view(s.head)[0].key)) {return}
	delivery_set_time(f, 4)
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return}
	key := rs.active_view(s.head)[0].key
	delivery_set_time(f, 5)
	if scenario == .Grant_Refusals {delivery_refuse_grants(t, root, s, key); return}
	if scenario == .Expired_Worker {delivery_expired_worker(t, f, root, key); return}
	if !testing.expect(t, watch_dispatch(s, key), "select agent Dispatch") {return}
	job, live := s.slots[0].job, &s.watch.live[0]
	dispatch, active := watch_active(s.head, key)
	step_ms := u64(8000) if capped else 0
	if !testing.expect(t, !is_terminal(s) && active && dispatch.phase == .Dispatched && s.head.last_ms == 5 &&
	                   s.slots[0].env.key == key && watch_slot_matches(s, 0) && job != nil && live.token != 0 &&
	                   s.slots[0].right.spent, "dispatch selected with a matching occupied slot and spent right") ||
	   !testing.expect(t, s.header.deadline_ms == 20000 && s.pool.step_timeouts_ms[key.ticket.step] == step_ms &&
	                   job.step_timeout_ms == step_ms) {
		return
	}
	remaining, in_time := fr.runner_remaining(job.owner)
	checked_now, clock_ok := job.owner.host.sample(job.owner.host.ctx)
	if !testing.expectf(t, clock_ok && checked_now == 5 && in_time && remaining == 19995 &&
	                    live.expiry == (8005 if capped else 20000) && job.turn_ms == live.expiry - checked_now,
	                    "dispatch deadline sample=%d clock_ok=%v run_remaining=%d in_time=%v turn_ms=%d expiry=%d",
	                    checked_now, clock_ok, remaining, in_time, job.turn_ms, live.expiry) {return}

	limit := time.tick_now()
	if scenario == .Malformed {
		for !fr.effect_job_ready(job) && time.tick_since(limit) < 3 * time.Second {time.sleep(time.Millisecond)}
		if !fr.effect_job_ready(job) {delivery_report_peer_failure(t, root, s, job, "malformed negotiation"); return}
		fr.effect_pool_join(s.pool, job)
		s.slots[0] = {}
		flags := delivery_peer_flags(root)
		negotiation_rejected := flags == {.Wrapper, .Exec, .Inputs, .Initialize, .Malformed} &&
		                        !job.nonlaunch && !job.scalars.turn_ran && !ring_started(&live.ring, live.token) &&
		                        !live.started && fr.job_token(job) == 0 &&
		                        fr.job_stop_source(job) == .None && job.status == .Failed
		if testing.expectf(t, negotiation_rejected,
		                   "malformed initialization milestones=%v pool_joined=true status=%v nonlaunch=%v stop=%v scalars=%v",
		                   flags, job.status, job.nonlaunch, fr.job_stop_source(job), job.scalars) {
			log.infof("malformed initialization milestones=%v status=%v pool_joined=true", flags, job.status)
		}
		return
	}

	turn := fmt.tprintf("%s/Turn", root)
	for !fr.effect_job_ready(job) && time.tick_since(limit) < 3 * time.Second {
		if ring_started(&live.ring, live.token) && os.exists(turn) {break}
		time.sleep(time.Millisecond)
	}
	if !ring_started(&live.ring, live.token) || !os.exists(turn) || fr.effect_job_ready(job) {
		delivery_report_peer_failure(t, root, s, job, "activation")
		return
	}
	if !testing.expect_value(t, delivery_peer_flags(root), DELIVERY_ACTIVE_FLAGS) ||
	   !testing.expect(t, fr.job_started(job) && !live.started, "ring activation precedes selected Start") {return}
	delivery_set_time(f, 6)
	before_start := s.stamp.revision
	if !testing.expect(t, watch_poll_slot(s, 0) && live.started && s.stamp.revision == before_start + 1) {return}
	line := watch_line(s.watch.current, key.ticket)
	a := -1
	if line != nil {a = mon_attempt(&line.engine, key)}
	if !testing.expect(t, a >= 0 && line.engine.attempts[a].start_ms == 6 &&
	                   line.engine.attempts[a].last_progress_ms == 6 &&
	                   line.engine.attempts[a].launches == 1 && line.session == .Absent,
	                   "selected Start at sample 6") {return}

	for !fr.effect_job_ready(job) && time.tick_since(limit) < 3 * time.Second {
		binding, notice, _ := watch_binding_live(live)
		if binding != 0 && notice == .Live_Conversational {break}
		time.sleep(time.Millisecond)
	}
	binding, notice, watermark := watch_binding_live(live)
	if binding == 0 || notice != .Live_Conversational || fr.effect_job_ready(job) {
		delivery_report_peer_failure(t, root, s, job, "binding")
		return
	}
	delivery_set_time(f, 10)
	if !testing.expect(t, watermark == 0 && watch_poll_slot(s, 0) && s.stamp.revision == before_start + 2 &&
	                   live.session == .Live_Conversational, "select the worker's binding notice") {return}
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && line.session == .Live_Conversational && line.sequence == 0 &&
	                   line.engine.attempts[a].last_heartbeat_ms == 10 &&
	                   line.engine.attempts[a].last_progress_ms == 6 && live.producer_seq == 0,
	                   "binding heartbeat does not advance stalled progress") {return}
	delivery_set_time(f, 2006)
	if !testing.expect(t, watch_poll_slot(s, 0) && s.stamp.revision == before_start + 3 &&
	                   s.head.last_ms == 2006 && live.fenced && live.stop_requested &&
	                   !fr.effect_pool_stopped(s.pool) && fr.job_stop_source(job) == .None,
	                   "stall Tick fences and requests the job drain") {return}
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && line.engine.attempts[a].phase == .Stopping &&
	                   line.engine.attempts[a].stop == .Stall && line.engine.attempts[a].plan == .Rerun &&
	                   line.engine.attempts[a].last_progress_ms == 6 &&
	                   s.watch.current.budget.nudges == 0 && s.watch.current.budget.replacements == 0,
	                   "selected Rerun stop with no debit or progress") {return}
	stopped := watch_join_stamp(s, 0)
	// A drain request becomes a job stop only once the worker observes its deadline.
	drain_until := u64(2006) + min(s.watch.input.policy.check_ms, PROGRESS_DRAIN_CAP_MS)
	if !testing.expect_value(t, job.stop_until, drain_until) {return}
	delivery_set_time(f, drain_until - 1)
	if !testing.expect(t, !fr.job_stop_requested(job) && !fr.effect_job_ready(job),
	                   "drain is still open one millisecond before expiry") {return}
	delivery_set_time(f, drain_until)
	limit = time.tick_now()
	for !fr.effect_job_ready(job) && time.tick_since(limit) < 5 * time.Second {time.sleep(time.Millisecond)}
	if !fr.effect_job_ready(job) {delivery_report_peer_failure(t, root, s, job, "interrupt and exit"); return}
	flags := delivery_peer_flags(root)
	if flags != DELIVERY_ACTIVE_FLAGS + {.Interrupt, .Ack, .Terminal, .Eof} ||
	   job.nonlaunch || job.status != .Cancelled || job.scalars.cleanup != .Succeeded ||
	   fr.job_stop_source(job) != .Job || fr.effect_pool_stopped(s.pool) {
		delivery_report_peer_failure(t, root, s, job, "clean job-scoped interruption")
		return
	}
	if !testing.expect(t, job.used && fr.job_token(job) == stopped.token && watch_slot_matches(s, 0)) ||
	   !testing.expect_value(t, delivery_projection(s, job, stopped, live).effects, rc.Effects_State.Unknown) {return}
	fr.effect_pool_join(s.pool, job)
	s.slots[0] = {}
	if !testing.expect(t, !job.used && job.handle == nil && fr.job_token(job) == 0 && !s.slots[0].in_use &&
	                   fr.joined_watch_interruption(job, stopped.token, stopped.env.dispatch_revision,
	                   key.ticket, stopped.route), "physical join retired the interrupted peer") ||
	   !testing.expect_value(t, delivery_projection(s, job, stopped, live).effects, rc.Effects_State.None_Outstanding) {return}
	log.infof("offline peer milestones=%v ring_active=true start_selected=true binding_selected=true " +
	          "stall_selected=true job_stop=true exited=true pool_joined=true slot_retired=true", flags)

	for field in ([6]string{"spent", "token", "route", "owner", "epoch", "ring"}) {
		hostile := stopped
		generation := live.ring.generation
		switch field {
		case "spent": hostile.right.spent = false
		case "token": hostile.token += 1
		case "route": hostile.route = .Claude_Code
		case "owner": hostile.env.owner_token = 0
		case "epoch": hostile.env.dispatch_revision += 1
		case "ring": live.ring.generation += 1
		}
		projected := delivery_projection(s, job, hostile, live)
		live.ring.generation = generation
		if !testing.expect(t, projected.effects == .Unknown, field) {return}
	}
	started, fenced, stop_requested, has_grant := live.started, live.fenced, live.stop_requested, s.has_grant
	for field in ([5]string{"started", "fence", "job_stop", "grant", "receipt"}) {
		switch field {
		case "started": live.started = false
		case "fence": live.fenced = false
		case "job_stop": live.stop_requested = false
		case "grant": s.has_grant = false
		case "receipt": live.delivery_unknown = true
		}
		projected := delivery_projection(s, job, stopped, live)
		live.started, live.fenced, live.stop_requested, s.has_grant = started, fenced, stop_requested, has_grant
		live.delivery_unknown = false
		if !testing.expect(t, projected.effects == .Unknown, field) {return}
	}
	// Feed overflow to a separate local ring with the same joined identity.
	loss := Watch_Live{
		token = live.token, ingress = live.ingress, started = live.started,
		fenced = live.fenced, stop_requested = live.stop_requested,
	}
	ring_reset(&loss.ring, live.ring.generation, live.ring.key)
	watch_start_sink(&loss.ring, stopped.token)
	for _ in 0 ..= PROGRESS_RING {
		watch_output(&loss, stopped.token, .Output, 1)
	}
	if !testing.expect(t, ring_lost(&loss.ring)) ||
	   !testing.expect_value(t, delivery_projection(s, job, stopped, &loss).effects, rc.Effects_State.Unknown) {return}

	// Positive settlement crosses the same host boundary as watch_settle
	// after it has retired the pool job and mapped its real receipt.
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil) {return}
	delivery_set_time(f, delivery_time(f) + 1)
	p := delivery_keyed(f, line, .Stop_Confirmed)
	p.input.request.seq = 0
	p.input.session = {}
	p.input.teardown = {key = key, exited = true, joined = true, retired = true,
	                    effects = delivery_projection(s, job, stopped, live).effects}
	mapped := delivery_projection(s, job, stopped, live)
	cost, verdict := watch_joined_cost(s, job, key, mapped, false)
	before := s.stamp
	if !testing.expect_value(t, verdict, Monitor_Verdict.Settle) ||
	   !testing.expect_value(t, cost, rc.Cost{}) {return}
	if scenario == .Freeze {
		delivery_joined_suffix(t, f, key, job, stopped, live)
		return
	}
	if scenario == .Expire {
		// A valid proposal at expiry-1 is still subject to the final
		// pre-selection resample. The actual clock supplies expiry.
		p.input.sample.now_ms = live.expiry - 1
		delivery_set_time(f, live.expiry)
	}
	if !testing.expect(t, watch_confirm_stop(s, line, p.input, cost, verdict, job, stopped, live)) {return}
	if scenario == .Expire {
		totals := watch_fold_totals(s.watch.current)
		testing.expect(t, s.stamp.revision == before.revision + 2 &&
		                  s.head.terminal.cause == .Timeout && s.head.last_ms == live.expiry &&
		                  s.watch.current.budget.replacements == 0 &&
		                  totals.unreported_n == 1 && totals.pending_n == 0)
		return
	}
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && line.key.ticket == key.ticket && line.key.attempt > key.attempt &&
	                   s.stamp.revision == before.revision + 1 && s.stamp.digest != before.digest &&
	                   s.watch.current.budget.replacements == 1 && s.watch.current.budget.nudges == 0 &&
	                   watch_fold_totals(s.watch.current).unreported_n == 1) {return}
	rotated := line.key
	head, stamp, status := delivery_read(f, s.watch.provisional, &f.readback[0], true)
	if !testing.expect(t, status.reason == .None && head != nil && stamp.digest == s.stamp.digest &&
	                   stamp.revision == s.stamp.revision && stamp.identity == s.stamp.identity) {return}
	s.head, s.scratch, s.stamp = head, &f.readback[0][1] if head == &f.readback[0][0] else &f.readback[0][0], stamp
	s.watch.current, s.watch.provisional = s.watch.provisional, s.watch.current
	delivery_set_time(f, delivery_time(f) + 1)
	if !testing.expect_value(t, watch_recover(s, {now_ms = delivery_time(f)}, false), Adv.Committed) {return}
	line = watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil && line.key.ticket == rotated.ticket && line.key.attempt > rotated.attempt) {return}
	entry, found := watch_active(s.head, line.key)
	testing.expect(t, found && entry.reservation_revision == s.stamp.revision && entry.dispatch_revision == 0 &&
	                  s.watch.current.budget.replacements == 1 && s.watch.current.budget.issued == 2 &&
	                  watch_fold_totals(s.watch.current).unreported_n == 1)
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_delivery_denied_stop_freezes :: proc(t: ^testing.T) {
		name: [posix.PATH_MAX + 1]u8
		root := delivery_root(t, &name)
		if root == "" {return}
		defer testing.expect(t, os.remove_all(root) == nil)
		f, err := new(Delivery_Fixture)
		if !testing.expect(t, err == nil) {return}
		defer delivery_close(t, f)
		if !delivery_open(t, f, root) {return}
		key, started := delivery_started(t, f)
		if !started {return}
		s := f.s
		w := s.watch
		line := watch_line(w.current, key.ticket)
		if !testing.expect(t, line != nil) {return}
		delivery_set_time(f, 2006)
		tick, proposed := delivery_tick(f, line)
		if !testing.expect(t, proposed.committed && proposed.effect.kind == .Stop_Attempt) ||
		   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = tick), Adv.Committed) {return}
		delivery_set_time(f, 2007)
		line = watch_line(w.current, key.ticket)
		if !testing.expect(t, line != nil) {return}
		stop := delivery_keyed(f, line, .Stop_Confirmed)
		stop.input.request.seq = 0
		stop.input.teardown = {key = key, exited = true, retired = true, effects = .None_Outstanding}
		denied := rc.replay_watch_input(&line.engine, &w.current.next, s.head, stop.input)
		if !testing.expect(t, denied.committed && denied.status == .Denied && denied.reason == .Teardown) {return}
		before := s.stamp
		// Missing join supplied to the host settlement boundary. The denial
		// can commit metadata but cannot authorize any replacement.
		if !testing.expect(t, watch_confirm_stop(s, line, stop.input, {}, .Pending, nil, {}, &w.live[0])) {return}
		testing.expect(t, s.stamp.revision == before.revision + 2 && s.head.terminal.cause == .Ambiguous &&
		                  watch_frozen_outstanding(s, key) && w.current.budget.replacements == 0 &&
		                  watch_fold_totals(w.current).pending_n == 1)
	}
}

@(private = "file")
delivery_joined_suffix :: proc(t: ^testing.T, f: ^Delivery_Fixture, key: rs.Key, job: ^fr.Job,
                               joined: Watch_Joined, live: ^Watch_Live) {
	s := f.s
	w := s.watch
	f.cancel = true
	if !testing.expect_value(t, delivery_advance(f, .Poll), Adv.Committed) {return}
	f.cancel = false
	frozen := s.stamp
	wrong_route := joined
	wrong_route.route = .Claude_Code
	if !testing.expect(t, s.head.terminal.cause == .Cancelled && watch_frozen_outstanding(s, key) &&
	                   watch_frozen_account(s, job, wrong_route, live) && w.suffix.count == 0) {return}
	live.nudge = 1
	refused := watch_frozen_account(s, job, joined, live)
	live.nudge = 0
	if !testing.expect(t, refused && w.suffix.count == 0 && s.stamp == frozen) ||
	   !testing.expect(t, watch_frozen_account(s, job, joined, live) && s.stamp == frozen && w.suffix.count == 1) ||
	   !testing.expect(t, watch_frozen_account(s, job, joined, live) && s.stamp == frozen && w.suffix.count == 1) {return}
	before := w.suffix
	totals := watch_fold_totals(w.current)
	for &workspaces in f.readback {
		head, stamp, status := delivery_read(f, w.provisional, &workspaces, true)
		if !testing.expect(t, status.reason == .None && head != nil && stamp.digest == frozen.digest &&
		                   stamp.revision == frozen.revision && stamp.identity == frozen.identity &&
		                   stamp.cursor != s.stamp.cursor && head.terminal == s.head.terminal) {return}
		s.head, s.stamp = head, stamp
		s.scratch = &workspaces[1] if head == &workspaces[0] else &workspaces[0]
		w.current, w.provisional = w.provisional, w.current
		w.suffix = {}
		if !testing.expect_value(t, watch_suffix_read(s), st.Reason.None) ||
		   !testing.expect(t, w.suffix == before && watch_fold_totals(w.current) == totals &&
		                   totals.unreported_n == 1 && totals.pending_n == 0) {return}
	}

	// Write an independent, canonically encoded second suffix for the
	// already-settled key. Only the physical reader can reject this copy.
	line := watch_line(w.current, key.ticket)
	if !testing.expect(t, line != nil && line.suffix_settled) {return}
	evidence := rp.job_scalars(job.scalars)
	evidence.terminal_receipt = true
	duplicate := watch_suffix_encode(frozen.digest, w.suffix.last, {
		key = key, evidence = evidence, image = line.image,
	})
	name: [14]u8
	if !testing.expect_value(t, write_immutable(s.host_fd, watch_suffix_name(&name, 1),
	                          duplicate[:], s.device), st.Reason.None) {return}
	head, stamp, status := delivery_read(f, w.provisional, &f.readback[0], true)
	if !testing.expect(t, status.reason == .None && head != nil && stamp.digest == frozen.digest) {return}
	s.head, s.stamp = head, stamp
	w.current, w.provisional = w.provisional, w.current
	w.suffix = {}
	testing.expect_value(t, watch_suffix_read(s), st.Reason.Corrupt)
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_delivery_joined_authority :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Replace)
	}

	@(test)
	watchproof_delivery_selection_expiry :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Expire)
	}

	@(test)
	watchproof_delivery_joined_suffix :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Freeze)
	}

	@(test)
	watchproof_delivery_uncapped_dispatch :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Uncapped)
	}

	@(test)
	watchproof_delivery_malformed_negotiation :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Malformed)
	}

	@(test)
	watchproof_delivery_physical_grant_refusals :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Grant_Refusals)
	}

	@(test)
	watchproof_delivery_worker_deadline_precedes_exec :: proc(t: ^testing.T) {
		delivery_joined_case(t, .Expired_Worker)
	}
}

// Replay the private take boundary against the trace. The ordinary CLI
// remains the harness for the public scheduler and recovery prefix.
@(private = "file")
delivery_take_trace :: proc(t: ^testing.T, f: ^Delivery_Fixture, trace: ^q.Trace) {
	key, started := delivery_started(t, f)
	if !started {return}
	s := f.s
	w := s.watch
	live := &w.live[0]
	binding := ad.Codex_Steer_Binding(live.ring.generation)
	variant := live.ring.generation - 1
	takes: u64
	take_checks: int
	ordinal: u32
	due: u64
take_steps: for raw, step in trace.states {
		record, re := q.expect_record(raw)
		a, ae := wp.decode_action(record, .Delivery)
		state, se := q.expect_record(q.field_value(record, "s"))
		if !testing.expect(t, re == nil && ae == nil && se == nil, fmt.tprintf("step %d: decode", step)) {return}
		switch a.op {
		case "Heartbeat":
			if a.outcome != "session_open" {continue}
			delivery_set_time(f, a.at)
			if !delivery_heartbeat(t, f, key, binding) {return}
		case "Tick":
			if ordinal != 0 || a.slot != 0 || a.outcome != "Nudge" ||
			   a.cancelled || a.lost || live.session != .Live_Conversational {continue}
			delivery_set_time(f, a.at)
			line := watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil) {return}
			p, tick := delivery_tick(f, line)
			if tick.status == .Idle && !tick.committed {continue}
			if !testing.expect(t, tick.committed && tick.effect.kind == .Send_Nudge) ||
			   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = p), Adv.Committed) {return}
			ordinal = tick.effect.ordinal
			due = min(watch_add_ms(a.at, w.input.policy.grace_ms), live.expiry)
		case "Publish":
			if a.outcome != "owner" {continue}
			if !testing.expect(t, ordinal == a.ordinal && ordinal != 0 &&
			                   watch_send(&live.mail, {binding, ordinal, due, DELIVERY_PROMPT},
			                              live.producer_seq)) {return}
		case "Take":
			take_checks += 1
			delivery_set_time(f, a.at)
			got, taken := watch_command(live, binding if a.binding == variant else 0)
			if taken {
				takes += 1
				if !testing.expect(t, got == (ad.Codex_Steer_Command{binding, ordinal, due, DELIVERY_PROMPT})) {return}
			}
			expected, err := q.expect_int(q.field_value(state, "takeCount"), u64)
			if !testing.expect(t, err == nil && expected == takes,
			                   fmt.tprintf("step %d Take takeCount expected %v got %v at now=%v due=%v",
			                                step, expected, takes, a.at, due)) {return}
		case "Nudge_Result":
			// The take-only consumer stops at the first retirement. The
			// separate mailbox regression checks real result selection.
			break take_steps
		case "init", "configure", "Reserve", "Dispatch", "Consume_Dispatch", "Start",
		     "Complete", "Stutter", "Progress", "Callback", "Output":
		case: testing.expect(t, false, fmt.tprintf("step %d unsupported take witness action %s", step, a.op)); return
		}
	}
	testing.expect(t, take_checks != 0, "witness has no mailbox take before retirement")
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_delivery_take_witness :: proc(t: ^testing.T) {
		path := os.get_env_alloc("NOKO_WATCHPROOF_DELIVERY_TAKE_ITF", context.allocator)
		defer delete(path)
		if !testing.expect(t, path != "", "set NOKO_WATCHPROOF_DELIVERY_TAKE_ITF") {return}
		trace: q.Trace
		defer q.destroy_trace(&trace)
		err, io := q.read_trace(&trace, path, context.allocator)
		if !testing.expect(t, err == nil && io == nil && len(trace.states) > 0) {return}
		name: [posix.PATH_MAX + 1]u8
		root := delivery_root(t, &name)
		if root == "" {return}
		defer testing.expect(t, os.remove_all(root) == nil)
		f, alloc := new(Delivery_Fixture)
		if !testing.expect(t, alloc == nil) {return}
		defer delivery_close(t, f)
		if !delivery_open(t, f, root) {return}
		delivery_take_trace(t, f, &trace)
	}
}
