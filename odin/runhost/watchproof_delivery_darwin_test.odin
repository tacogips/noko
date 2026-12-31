#+build darwin
#+test
package runhost

import "core:os"
import "core:fmt"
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
delivery_now :: proc(ctx: rawptr) -> (u64, bool) {return (^Delivery_Fixture)(ctx).now, true}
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
delivery_open :: proc(t: ^testing.T, f: ^Delivery_Fixture, root: string, grant: fr.Grant = {}) -> bool {
	a := context.allocator
	source, shaped := wp.plan_source(f.source[:], 3, 2, false)
	if !testing.expect(t, shaped && wp.open_normal_plan(&f.plan, source, a)) {return false}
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
	p := Watch_Proposal{input = {sample = {now_ms = f.now}, route = f.s.watch.current.route, request = req}}
	p.input.session.state = line.session
	if line.session == .Live_Conversational {p.input.session.bound = line.epoch}
	return p
}

@(private = "file")
delivery_started :: proc(t: ^testing.T, f: ^Delivery_Fixture) -> (rs.Key, bool) {
	s := f.s
	f.now = 1
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return {}, false}
	seed := rs.active_view(s.head)[0].key
	f.now = 2
	if !testing.expect_value(t, delivery_advance(f, .Dispatch, seed), Adv.Committed) {return {}, false}
	f.now = 3
	if !testing.expect_value(t, delivery_advance(f, .Complete, seed, .Success), Adv.Committed) {return {}, false}
	f.now = 4
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return {}, false}
	key := rs.active_view(s.head)[0].key
	line := watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil) {return {}, false}
	_, text, valid := watch_input(s, key)
	if !testing.expect(t, valid) {return {}, false}

	f.now = 5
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

	f.now = 6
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
	                      line.engine.attempts[0].last_heartbeat_ms == f.now)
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
		f.now = 14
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
			f.now = 10
			if !delivery_heartbeat(t, f, key, 17) {return}
			s := f.s
			w := s.watch
			line := watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil) {return}
			f.now = 2006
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
				refused, _ := st.recover_watch(&s.owner, s.token, stale, head, s.binding, {now_ms = f.now},
				                               {}, s.scratch, {})
				if !testing.expect_value(t, refused.status.reason, st.Reason.Stale) {return}
				if !is_terminal(s) {
					if !testing.expect_value(t, watch_recover(s, {now_ms = f.now}, false), Adv.Committed) ||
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
			f.now = 10
			if !delivery_heartbeat(t, f, key, binding) {return}
			line := watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil) {return}
			f.now = 2006
			p, tick := delivery_tick(f, line)
			if !testing.expect(t, tick.committed && tick.effect.kind == .Send_Nudge) ||
			   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = p), Adv.Committed) {return}
			line = watch_line(w.current, key.ticket)
			if !testing.expect(t, line != nil && line.pending == tick.effect.ordinal && w.current.budget.nudges == 1) {return}
			ordinal := tick.effect.ordinal
			due := min(watch_add_ms(f.now, w.input.policy.grace_ms), live.expiry)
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
			f.now = due
			if scenario >= 2 {
				f.now = 2007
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
				f.now = 2008
			}
			result, watermark := watch_result(live, ordinal, f.now >= due)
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
DELIVERY_PEER :: `#!/bin/sh
expect_method() {
    IFS= read -r request || exit 81
    case "$request" in *\"method\":\"$1\"*) ;; *) exit 82;; esac
}
[ "$1" = app-server ] || exit 83
expect_method initialize
printf '%s\n' '{"id":1,"result":{}}'
expect_method initialized
expect_method thread/start
printf '%s\n' '{"id":2,"result":{"thread":{"id":"fixture-thread"},"sandbox":"read-only","approvalPolicy":"never"}}'
expect_method turn/start
printf '%s\n' '{"id":3,"result":{"turn":{"id":"fixture-turn","status":"inProgress"}}}' \
    '{"method":"item/reasoning/textDelta","params":{"threadId":"fixture-thread","itemId":"reasoning","delta":"started"}}'
expect_method turn/interrupt
printf '%s\n' '{"id":4,"result":{}}' \
    '{"method":"turn/completed","params":{"turn":{"id":"fixture-turn","status":"interrupted"},"threadId":"fixture-thread"}}'
while IFS= read -r request; do :; done
`

@(private = "file")
delivery_grant :: proc(t: ^testing.T, root: string) -> (fr.Grant, bool) {
	// The grant borrows temporary strings for the enclosing test. Its fixed
	// local executable is the only process the guest can start.
	exe, work := fmt.tprintf("%s/peer", root), fmt.ctprintf("%s/work", root)
	home := fmt.ctprintf("%s/work/home", root)
	if !testing.expect(t, os.write_entire_file_from_string(exe, DELIVERY_PEER,
	                   {.Read_User, .Write_User, .Execute_User}) == nil) ||
	   !testing.expect(t, posix.mkdir(work, transmute(posix.mode_t)u16(0o700)) == .OK) ||
	   !testing.expect(t, posix.mkdir(home, transmute(posix.mode_t)u16(0o700)) == .OK) {return {}, false}
	return fr.watch_codex_grant(exe, string(work), string(home), fmt.tprintf("fixture-%d", posix.getpid()), true, true)
}

@(private = "file")
delivery_projection :: proc(s: ^Session, job: ^fr.Job, joined: Watch_Joined, live: ^Watch_Live) -> rp.Mapped {
	scalars := rp.job_scalars(job.scalars)
	mapped := rp.map_outcome(scalars)
	watch_project_interruption(s, job, joined, live, false, &scalars, &mapped)
	return mapped
}

@(private = "file")
Delivery_Join_Case :: enum {Replace, Expire, Freeze}

@(private = "file")
delivery_joined_case :: proc(t: ^testing.T, scenario: Delivery_Join_Case) {
	name: [posix.PATH_MAX + 1]u8
	root := delivery_root(t, &name)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	grant, valid := delivery_grant(t, root)
	if !testing.expect(t, valid) {return}
	f, err := new(Delivery_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer delivery_close(t, f)
	if !delivery_open(t, f, root, grant) {return}
	s := f.s
	s.pool, err = new(fr.Effect_Pool, s.a)
	if !testing.expect(t, err == nil &&
	                   fr.effect_pool_create(s.pool, s.a, s.identity.run_id, 0, s.header.deadline_ms,
	                                         now_ctx = f, now_checked = delivery_now)) {return}
	f.now = 1
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return}
	f.now = 2
	if !testing.expect(t, watch_dispatch(s, rs.active_view(s.head)[0].key)) {return}
	f.now = 4
	if !testing.expect_value(t, delivery_advance(f, .Reserve), Adv.Committed) {return}
	key := rs.active_view(s.head)[0].key
	f.now = 5
	if !testing.expect(t, watch_dispatch(s, key)) {return}
	job, live := s.slots[0].job, &s.watch.live[0]
	limit := time.tick_now()
	for !ring_started(&live.ring, live.token) && !fr.effect_job_ready(job) &&
	    time.tick_since(limit) < 3 * time.Second {
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, ring_started(&live.ring, live.token), "offline peer reached the active turn") {return}
	f.now = 6
	if !testing.expect(t, watch_poll_slot(s, 0) && live.started) {return}
	// Consume the binding notice if it is queued. Rerun policy uses the
	// same stop independently of whether the notice has been selected.
	if !testing.expect(t, watch_poll_slot(s, 0)) {return}
	f.now = 2006
	if !testing.expect(t, watch_poll_slot(s, 0)) {return}
	for _ in 0 ..< 3 {
		if live.fenced {break}
		// A queued binding notice or output can win the first poll.
		f.now = max(f.now + 1, live.next_tick)
		if !testing.expect(t, watch_poll_slot(s, 0)) {return}
	}
	if !testing.expect(t, live.fenced && live.stop_requested && fr.job_stop_source(job) == .Job) {return}
	stopped := watch_join_stamp(s, 0)
	limit = time.tick_now()
	for !fr.effect_job_ready(job) && time.tick_since(limit) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, fr.effect_job_ready(job)) {return}
	if !testing.expect_value(t, delivery_projection(s, job, stopped, live).effects, rc.Effects_State.Unknown) {return}
	fr.effect_pool_join(s.pool, job)
	s.slots[0] = {}
	if !testing.expect(t, fr.joined_watch_interruption(job, stopped.token, stopped.env.dispatch_revision,
	                   key.ticket, stopped.route), "physical join retired the interrupted peer") ||
	   !testing.expect_value(t, delivery_projection(s, job, stopped, live).effects, rc.Effects_State.None_Outstanding) {return}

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
	line := watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, line != nil) {return}
	f.now += 1
	p := delivery_keyed(f, line, .Stop_Confirmed)
	p.input.request.seq = 0
	p.input.session = {}
	p.input.teardown = {key = key, exited = true, joined = true, retired = true,
	                    effects = delivery_projection(s, job, stopped, live).effects}
	mapped := delivery_projection(s, job, stopped, live)
	cost, verdict := watch_joined_cost(s, job, key, mapped, false)
	before := s.stamp
	if !testing.expect_value(t, verdict, Monitor_Verdict.Settle) {return}
	if scenario == .Freeze {
		delivery_joined_suffix(t, f, key, job, stopped, live)
		return
	}
	if scenario == .Expire {
		// A valid proposal at expiry-1 is still subject to the final
		// pre-selection resample. The actual clock supplies expiry.
		p.input.sample.now_ms = live.expiry - 1
		f.now = live.expiry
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
	f.now += 1
	if !testing.expect_value(t, watch_recover(s, {now_ms = f.now}, false), Adv.Committed) {return}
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
		f.now = 2006
		tick, proposed := delivery_tick(f, line)
		if !testing.expect(t, proposed.committed && proposed.effect.kind == .Stop_Attempt) ||
		   !testing.expect_value(t, delivery_advance(f, .Watch_Meta, key, p = tick), Adv.Committed) {return}
		f.now = 2007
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
			f.now = a.at
			if !delivery_heartbeat(t, f, key, binding) {return}
		case "Tick":
			if ordinal != 0 || a.slot != 0 || a.outcome != "Nudge" ||
			   a.cancelled || a.lost || live.session != .Live_Conversational {continue}
			f.now = a.at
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
			f.now = a.at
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
