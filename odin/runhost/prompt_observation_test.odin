#+test
#+build darwin
package runhost

import "base:intrinsics"
import "../adapter"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Observation_Clock :: struct {
	now: u64,
	ok: bool,
	boot: [16]u8,
}

@(private = "file")
observation_now :: proc(ctx: rawptr) -> (u64, bool) {
	clock := (^Observation_Clock)(ctx)
	return intrinsics.atomic_load_explicit(&clock.now, .Acquire),
	       intrinsics.atomic_load_explicit(&clock.ok, .Acquire)
}

@(private = "file")
observation_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	return (^Observation_Clock)(ctx).boot, true
}

@(private = "file")
observation_time :: proc(clock: ^Observation_Clock, now: u64, ok := true) {
	intrinsics.atomic_store_explicit(&clock.now, now, .Release)
	intrinsics.atomic_store_explicit(&clock.ok, ok, .Release)
}

@(private = "file")
Observation_Turn :: struct {
	session: ^Session,
	key: rs.Key,
}

@(private = "file")
observation_close :: proc(turn: ^Observation_Turn) {
	s := turn.session
	if s == nil {return}
	if s.pool != nil {
		fr.effect_pool_destroy(s.pool)
		free(s.pool, s.a)
	}
	progress_release(s)
	prompt_release(s)
	if s.out != nil {free(s.out, s.a)}
	free(s, s.a)
	turn^ = {}
}

// lifetime: clock and the grant strings belong to the fixture and survive close.
@(private = "file")
observation_session :: proc(t: ^testing.T, clock: ^Observation_Clock, grant: fr.Grant) -> (turn: Observation_Turn, ok: bool) {
	s, session_err := new(Session)
	testing.expect(t, session_err == nil && s != nil) or_return
	building := Observation_Turn{session = s}
	published := false
	defer if !published {observation_close(&building)}
	platform := Platform{ctx = clock, now_ms = observation_now, boot_uuid = observation_boot}
	s.a, s.platform, s.clock_ctx = context.allocator, platform, {platform = platform}
	s.has_grant, s.grant = true, prompt_resolved_grant(grant)
	out, report_err := new(Report, s.a)
	testing.expect(t, report_err == nil && out != nil) or_return
	s.out = out
	testing.expect(t, prompt_new(s)) or_return
	published = true
	return building, true
}

// A successful setup owns the session and its host without issuing a worker.
@(private = "file")
observation_setup :: proc(t: ^testing.T, clock: ^Observation_Clock, root: string) -> (turn: Observation_Turn, ok: bool) {
	grant, configured := ps_grant(t, root)
	testing.expect(t, configured) or_return
	start, clocked := observation_now(clock)
	testing.expect(t, clocked) or_return
	config := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 6, deadline_ms = 600000, prompt_limit = 200}
	building, made := observation_session(t, clock, grant)
	made or_return
	published := false
	defer if !published {observation_close(&building)}
	s := building.session
	h, reason := prompt_host_create(root, transmute([]u8)string(PS_PLAN), 7, clock.boot, start, s.grant, config, s.a)
	testing.expect_value(t, reason, st.Reason.None) or_return
	prompt_attach(s, h)
	reserve := prompt_host_step(h, {event = {op = .Reserve}}, start, false, {})
	ps_committed(t, reserve) or_return
	seed := reserve.record.issued[0]
	ps_committed(t, prompt_host_step(h, {event = {op = .Dispatch, key = seed}}, start, false, {})) or_return
	ps_committed(t, prompt_host_step(h, {event = {op = .Complete, key = seed, outcome = .Success}}, start, false, {})) or_return
	agent := prompt_host_step(h, {event = {op = .Reserve}}, start, false, {})
	ps_committed(t, agent) or_return
	building.key = agent.record.issued[0]
	prompt_sync(s)
	testing.expect(t, make_pool(s, start, s.header.deadline_ms)) or_return
	published = true
	return building, true
}

@(private = "file")
observation_dispatch :: proc(t: ^testing.T, turn: ^Observation_Turn, text: string, rejection: rp.Rejection = .None) -> bool {
	s, key := turn.session, turn.key
	p := s.prompt
	facts, assembled, measured := prompt_measure(rejection, text, p.input[:])
	if !testing.expect(t, measured) {return false}
	p.input_n = copy(p.input[:], assembled)
	p.input_key, p.measured = key, facts
	now, _ := observation_now(s.platform.ctx)
	result := prompt_host_step(p.host, {event = {op = .Dispatch, key = key}}, now, false, facts)
	prompt_sync(s)
	return ps_committed(t, result)
}

@(private = "file")
observation_issue :: proc(turn: ^Observation_Turn, generation := u64(1)) -> (^fr.Job, bool) {
	s, key := turn.session, turn.key
	p := s.prompt
	effect := fr.Effect{ticket = key.ticket, kind = .Agent, step_id = "work", node_id = "ag", input = string(p.input[:p.input_n])}
	job, issued := prompt_begin(s, key, effect, &s.grant, generation)
	if !issued || job == nil {return nil, false}
	env := Envelope{slot_generation = generation, owner_token = s.token, key = key, dispatch_revision = s.head.active[0].dispatch_revision}
	right := Right{
		key = key, owner_token = s.token, slot_generation = generation,
		dispatch_revision = env.dispatch_revision, spent = true, present = true,
	}
	s.slots[0] = {in_use = true, job = job, env = env, right = right}
	mon_bind(s, 0, job, env)
	return job, true
}

@(private = "file")
OBSERVATION_CLEAN :: fr.Job_Scalars{valid = true, reason = .Provider_Refused, cleanup = .Succeeded, turn_ran = true, stop = .Refused, refused = true}

@(private = "file")
observation_refusals :: proc(t: ^testing.T, env: Envelope, s: ^Session) {
	before := s.stamp
	for i in 0 ..< 4 {
		bad := env
		switch i {
		case 0: bad.slot_generation += 1
		case 1: bad.owner_token += 1
		case 2: bad.key.attempt += 1
		case 3: bad.dispatch_revision += 1
		}
		testing.expect_value(t, deliver(s, bad, .Failed, nil), Adv.Stale)
		testing.expect_value(t, s.stamp.revision, before.revision)
		testing.expect_value(t, s.stamp.digest, before.digest)
	}
}

@(test)
prompt_observation_late_callbacks_are_stale :: proc(t: ^testing.T) {
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	if !observation_dispatch(t, &turn, "dispatch input") {return}
	job, issued := observation_issue(&turn)
	if !testing.expect(t, issued) {return}
	s := turn.session
	observation_refusals(t, s.slots[0].env, s)
	fr.effect_pool_join(s.pool, job)
	job.scalars = OBSERVATION_CLEAN
	observation_time(&clock, 1001)
	testing.expect(t, prompt_start(s) && s.mon.live.start_committed)
	testing.expect(t, prompt_settle(s, 0) && prompt_parked(s))
}

@(test)
prompt_observation_only_a_clean_joined_refusal_parks :: proc(t: ^testing.T) {
	Row :: enum {Clean, Truncated, Missing_Start, Contested, Cleanup_Failed, Unknown, Partial, Stale_Generation}
	for row in Row {
		path: [1100]u8
		root, ready := ps_root(t, path[:])
		if !ready {return}
		clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
		turn, ok := observation_setup(t, &clock, root)
		if !ok {return}
		defer observation_close(&turn)
		if !observation_dispatch(t, &turn, "dispatch input") {return}
		s := turn.session
		job, started := observation_issue(&turn)
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(s.pool, job)
		outcome := adapter.Step_Outcome{
			reason = .Refused, stop = .Refused, turn_ran = true, turn_completed = true,
			cleanup = .Succeeded, evidence = adapter.ALL_EVIDENCE - {.Stop_Ok},
		}
		#partial switch row {
		case .Truncated: outcome.reason, outcome.stop = .Truncated, .Truncated
		case .Contested: outcome.tools_ran = true
		case .Cleanup_Failed: outcome.cleanup, outcome.cleanup_failed = .Failed, true
		case .Unknown: outcome.unknown_outcome = true
		case .Partial: outcome.turn_completed = false
		}
		job.scalars = fr.scalars_of(&outcome)
		if row != .Missing_Start {
			observation_time(&clock, 1001)
			testing.expectf(t, prompt_start(s) && s.mon.live.start_committed, "%v: Start did not commit", row)
		}
		if row == .Stale_Generation {
			bad := s.slots[0].env
			bad.slot_generation += 1
			before := s.stamp
			testing.expect_value(t, deliver(s, bad, .Failed, nil), Adv.Stale)
			testing.expect(t, s.stamp == before && !prompt_parked(s))
			outcome.reason, outcome.stop = .Truncated, .Truncated
			job.scalars = fr.scalars_of(&outcome)
		}
		observation_time(&clock, 1002)
		testing.expectf(t, prompt_settle(s, 0), "%v: settlement failed", row)
		parks := row == .Clean
		view := prompt_host_view(s.prompt.host)
		testing.expectf(t, prompt_parked(s) == parks, "%v: unexpected park decision", row)
		testing.expectf(t, (view.terminal == .None) == parks, "%v: unexpected cause %v", row, view.terminal)
		if !parks {
			_, repair := prompt_host_repair(s.prompt.host, {id = 1, head = view.revision, text = "ok", consent = true,
			                                               boot = clock.boot, now_ms = 1002, grant = s.grant})
			testing.expect(t, repair.deny != .None || repair.reason != .None)
			testing.expect_value(t, prompt_host_view(s.prompt.host), view)
		}
		grant := s.grant
		observation_close(&turn)
		reopened, reason := prompt_host_open(root, 7, context.allocator, &grant)
		if !testing.expect(t, reason == .None && reopened != nil) {return}
		testing.expect_value(t, prompt_host_view(reopened), view)
		prompt_host_close(reopened)
	}
}

@(private = "file")
observation_preconsume :: proc(t: ^testing.T, corrupt: bool) {
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	s := turn.session
	if !observation_dispatch(t, &turn, "dispatch input") {return}
	leaf := strings.concatenate({root, "/h-0000000000000007/source"}, context.temp_allocator)
	allocator := s.a
	saved, err := os.read_entire_file(leaf, allocator)
	if !testing.expect(t, err == nil && len(saved) > 0) {return}
	defer delete(saved, allocator)
	defer if corrupt {testing.expect(t, os.write_entire_file(leaf, saved, {.Read_User, .Write_User}) == nil)}
	if corrupt {
		old := saved[0]
		saved[0] = '['
		changed := os.write_entire_file(leaf, saved, {.Read_User, .Write_User})
		saved[0] = old
		if !testing.expect(t, changed == nil) {return}
	}
	entry := s.head.active[0]
	right := Right{key = turn.key, owner_token = s.token, slot_generation = 1,
	               dispatch_revision = entry.dispatch_revision, present = true}
	owner, binding := prompt_owner_ok(s)
	sample, lost := current_sample(s)
	_, remaining := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms)
	right_spent := consume_start(&right, {
		live_key = entry.key, has_live = true, dispatch_revision = entry.dispatch_revision,
		owner_ok = owner && binding, has_authority = s.has_grant && fr.grant_valid(&s.grant),
		cancelled = sample.cancel, clock_ok = !lost, remaining_ok = remaining, terminal = is_terminal(s),
	})
	testing.expect(t, right_spent == !corrupt)
	if right_spent {
		job, issued := observation_issue(&turn)
		testing.expect(t, issued && job != nil)
	}
	testing.expect(t, s.slots[0].in_use == !corrupt)
	if corrupt {
		testing.expect(t, !s.mon.live.active)
		grant := s.grant
		observation_close(&turn)
		replayed, reason := prompt_host_open(root, 7, context.allocator, &grant)
		if replayed != nil {prompt_host_close(replayed)}
		testing.expectf(t, replayed == nil && reason == .Corrupt, "changed source replay: %v", reason)
	}
}

@(test)
prompt_observation_substituted_authority_is_refused :: proc(t: ^testing.T) {
	observation_preconsume(t, false)
	observation_preconsume(t, true)
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	s, h := turn.session, turn.session.prompt.host
	owner, binding := prompt_owner_ok(s)
	testing.expect(t, owner && binding)
	for leaf in ([3]string{"binding", PROMPT_MANIFEST_NAME, "source"}) {
		file := strings.concatenate({root, "/h-0000000000000007/", leaf}, context.temp_allocator)
		saved, err := os.read_entire_file(file, s.a)
		if !testing.expect(t, err == nil && len(saved) != 0) {return}
		defer delete(saved, s.a)
		changed := os.write_entire_file(file, saved[:len(saved)-1], {.Read_User, .Write_User})
		defer testing.expect(t, os.write_entire_file(file, saved, {.Read_User, .Write_User}) == nil)
		if !testing.expect(t, changed == nil) {return}
		owner, binding = prompt_owner_ok(s)
		testing.expectf(t, owner && !binding, "%s substitution was accepted", leaf)
	}
	grant := s.grant
	s.grant.model = strings.concatenate({grant.model, "-alternate"}, context.temp_allocator)
	owner, binding = prompt_owner_ok(s)
	testing.expect(t, owner && !binding)
	s.grant = grant
	owner, binding = prompt_owner_ok(s)
	testing.expect(t, owner && binding)
	if !observation_dispatch(t, &turn, "dispatch input") {return}
	token := h.token
	h.token += 1
	owner, binding = prompt_owner_ok(s)
	testing.expect(t, !owner && binding)
	job, started := observation_issue(&turn)
	testing.expect(t, job == nil && !started)
	h.token = token
	owner, binding = prompt_owner_ok(s)
	testing.expect(t, owner && binding)
	job, started = observation_issue(&turn)
	testing.expect(t, job != nil && started)
}

@(test)
prompt_observation_both_turns_use_the_remaining_time :: proc(t: ^testing.T) {
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	s, h := turn.session, turn.session.prompt.host
	observation_time(&clock, 2000)
	longer: [100]u8
	for &b in longer {b = 'x'}
	if !observation_dispatch(t, &turn, string(longer[:])) {return}
	first, issued := observation_issue(&turn)
	if !testing.expect(t, issued) {return}
	testing.expect_value(t, first.turn_ms, u64(300000))
	fr.effect_pool_join(s.pool, first)
	first.scalars = OBSERVATION_CLEAN
	observation_time(&clock, 2001)
	if !testing.expect(t, prompt_start(s) && prompt_settle(s, 0) && prompt_parked(s)) {return}
	before := prompt_host_view(h)
	grant := s.grant
	observation_close(&turn)
	observation_time(&clock, 594000)
	turn, setup = observation_session(t, &clock, grant)
	if !setup {return}
	s = turn.session
	reopened, reason := prompt_host_open(root, 7, s.a, &grant)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	h = reopened
	prompt_attach(s, h)
	testing.expect_value(t, prompt_host_view(h), before)
	if !testing.expect(t, make_pool(s, s.header.start_ms, s.header.deadline_ms)) {return}
	class, result := prompt_host_repair(h, {id = 1, head = before.revision, text = "ok", consent = true,
	                                     boot = clock.boot, now_ms = 594000, grant = s.grant})
	if !testing.expect(t, class == .Fresh) || !ps_committed(t, result) {return}
	turn.key = result.record.issued[0]
	prompt_sync(s)
	if !observation_dispatch(t, &turn, "ok", .Provider_Refusal) {return}
	if !observation_hold(t, s) {return}
	second, repaired := observation_issue(&turn, 2)
	if !testing.expect(t, repaired) {return}
	testing.expect_value(t, second.turn_ms, u64(7000))
	_ = observation_ready(t, root)
	observation_release_gate(t, root)
	fr.effect_pool_join(s.pool, second)
}

@(private = "file")
observation_lose_clock :: proc(ctx: rawptr) {
	clock := (^Observation_Clock)(ctx)
	intrinsics.atomic_store_explicit(&clock.ok, false, .Release)
}

// An offline fake signals readiness only after reading stdin and stays live
// until the test releases it. It has the same private grant as the missing
// executable used by the other observations.
@(private = "file")
observation_hold :: proc(t: ^testing.T, s: ^Session) -> bool {
	script := `#!/bin/sh
/bin/cat >/dev/null
printf ready >test-ready
tries=0
while test ! -f test-release && test "$tries" -lt 1000; do
    /bin/sleep 0.01
    tries=$((tries + 1))
done
test -f test-release
`
	return testing.expect(t, os.write_entire_file_from_string(s.grant.executable, script,
	                       {.Read_User, .Write_User, .Execute_User}) == nil)
}

@(private = "file")
observation_ready :: proc(t: ^testing.T, root: string) -> bool {
	ready := strings.concatenate({root, "/test-ready"}, context.temp_allocator)
	start := time.tick_now()
	for !os.exists(ready) && time.tick_since(start) < 5 * time.Second {
		time.sleep(10 * time.Millisecond)
	}
	return testing.expect(t, os.exists(ready), "the offline provider did not reach its barrier")
}

@(private = "file")
observation_release_gate :: proc(t: ^testing.T, root: string) {
	leaf := strings.concatenate({root, "/test-release"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file_from_string(leaf, "", {.Read_User, .Write_User}) == nil)
}

@(private = "file")
observation_stall :: proc(t: ^testing.T) {
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	s := turn.session
	if !observation_hold(t, s) || !observation_dispatch(t, &turn, "dispatch input") {return}
	job, issued := observation_issue(&turn)
	if !testing.expect(t, issued) {return}
	if !observation_ready(t, root) {
		observation_release_gate(t, root)
		return
	}
	observation_time(&clock, 1001)
	testing.expect(t, prompt_start(s) && s.mon.live.start_committed)
	observation_time(&clock, 6000)
	testing.expect(t, prompt_poll(s) && !s.mon.live.stopping)
	observation_time(&clock, 6001)
	testing.expect(t, prompt_poll(s) && s.mon.live.stopping)
	observation_release_gate(t, root)
	fr.effect_pool_join(s.pool, job)
	// A joined worker with known effects settles the stall as Timeout.
	job.scalars = {valid = true, reason = .Timed_Out, cleanup = .Succeeded, turn_ran = true, turn_completed = true}
	testing.expect(t, prompt_settle(s, 0))
	view := prompt_host_view(s.prompt.host)
	testing.expect(t, view.terminal == .Timeout && view.phase != .Parked)
	grant := s.grant
	observation_close(&turn)
	reopened, reason := prompt_host_open(root, 7, context.allocator, &grant)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer prompt_host_close(reopened)
	testing.expect_value(t, prompt_host_view(reopened), view)
}

@(test)
prompt_observation_clock_edges :: proc(t: ^testing.T) {
	Row :: struct {now: u64, ok: bool, lose_after_walk: bool, turn_ms: u64}
	for row in ([?]Row{{600999, true, false, 1}, {601000, true, false, 0}, {601001, true, false, 0},
	                 {999, true, false, 0}, {1001, false, false, 0}, {1001, true, true, 0}}) {
		path: [1100]u8
		root, ready := ps_root(t, path[:])
		if !ready {return}
		clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
		turn, setup := observation_setup(t, &clock, root)
		if !setup {return}
		defer observation_close(&turn)
		if !observation_dispatch(t, &turn, "dispatch input") {return}
		observation_time(&clock, row.now, row.ok)
		if row.lose_after_walk {
			turn.session.prompt.after_walk, turn.session.prompt.after_walk_ctx = observation_lose_clock, &clock
		}
		job, issued := observation_issue(&turn)
		if !testing.expectf(t, issued == (row.turn_ms != 0), "clock case %v", row) {return}
		if issued {testing.expect_value(t, job.turn_ms, row.turn_ms)}
	}
	observation_stall(t)
}

// Synthetic capacity rows enter the same pair and engine preflight used by
// prompt_host_repair. No synthetic cursor or proof record is persisted.
@(private = "file")
observation_repair_preflight :: proc(t: ^testing.T, h: ^Prompt_Host) {
	prior, after := h.head, h.scratch
	proposal := rs.prepare(prior, h.plan, h.policy.header.identity, prior.revision, {now_ms = prior.last_ms},
	                       {event = {op = .Prompt_Retry, key = h.chain.parent}}, after)
	if !testing.expect_value(t, proposal.status, rs.Status.Prepared) {return}
	buffer: [fr.MAX_TEXT_BYTES]u8
	facts, _, measured := prompt_measure(.Local_Overflow, "ok", buffer[:])
	if !testing.expect(t, measured) {return}
	facts.retry_id, facts.boot, facts.supplied_grant = 1, h.policy.boot, h.policy.grant
	facts.owner_ok, facts.consent = true, true
	engine := &h.engines.cur
	original_prior, original_after := prior.revision, after.revision
	original_engine, original_n := engine.revision, engine.receipt_n
	original_attempt := prior.highest_attempt
	defer {
		prior.highest_attempt = original_attempt
		prior.revision, after.revision = original_prior, original_after
		engine.revision, engine.receipt_n = original_engine, original_n
	}
	Row :: struct {journal, engine, attempt: u64, receipts: u32, deny: Prompt_Deny, repair: rp.Repair_Deny}
	journal := u64(st.PROMPT_MAX_REVISION - 2 - rc.SETTLE_RESERVE)
	receipts := u32(rc.MAX_REQUESTS - rc.SETTLE_RESERVE)
	attempt := u64(h.policy.header.limit) + rs.MAX_REPLACEMENTS
	for row in ([?]Row{
		{original_prior, original_engine, original_attempt, original_n, .None, .None},
		{journal, original_engine, original_attempt, original_n, .None, .None},
		{journal + 1, original_engine, original_attempt, original_n, .Repair, .Revisions},
		{original_prior, rc.MAX_REVISION - 1, original_attempt, original_n, .None, .None},
		{original_prior, rc.MAX_REVISION, original_attempt, original_n, .Engine, .None},
		{original_prior, original_engine, original_attempt, receipts, .None, .None},
		{original_prior, original_engine, original_attempt, receipts + 1, .Repair, .Revisions},
		{original_prior, original_engine, attempt - 1, original_n, .None, .None},
		{original_prior, original_engine, attempt, original_n, .Repair, .Attempts},
	}) {
		prior.highest_attempt = row.attempt
		prior.revision, after.revision = row.journal, row.journal + 1
		engine.revision, engine.receipt_n = row.engine, row.receipts
		record := proposal.record
		record.expected, record.revision = prior.revision, after.revision
		facts.retry_head = record.expected
		receipt: st.Prompt_Receipt
		deny, repair := prompt_pair_repair(&h.policy, engine, &h.engines.next, prior, after, &record, &h.chain, facts, &receipt)
		testing.expectf(t, deny == row.deny && repair == row.repair, "preflight %v got %v %v", row, deny, repair)
		testing.expect_value(t, receipt.charge, u32(1) if row.deny == .None else 0)
	}
}

@(private = "file")
observation_last_sequence :: proc(t: ^testing.T) {
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	if !observation_dispatch(t, &turn, "input") {return}
	h := turn.session.prompt.host
	if !ps_committed(t, prompt_host_step(h, {event = {op = .Progress, key = turn.key}}, 1001, false, {})) {return}
	complete := rs.prepare(h.head, h.plan, h.policy.header.identity, h.head.revision, {now_ms = 1002},
	                       {event = {op = .Complete, key = turn.key, outcome = .Failed}}, h.scratch)
	if !testing.expect_value(t, complete.status, rs.Status.Prepared) {return}
	engine := &h.engines.cur
	old := engine.attempts[0].last_seq
	defer engine.attempts[0].last_seq = old
	for seq in ([2]u64{max(u64)-1, max(u64)}) {
		engine.attempts[0].last_seq = seq
		receipt, deny, _ := prompt_pair(&h.policy, h.plan, engine, &h.engines.next, h.engines.image[:],
		                                h.head, h.scratch, &complete.record, &h.chain, {})
		testing.expect_value(t, deny, Prompt_Deny.None if seq < max(u64) else .Engine)
		if deny == .None {testing.expect_value(t, receipt.request.seq, max(u64))}
	}
}

@(private = "file")
observation_heartbeat :: proc(t: ^testing.T, turn: ^Observation_Turn, successor: rs.Key) {
	s := turn.session
	h := s.prompt.host
	turn.key = successor
	prompt_sync(s)
	if !observation_dispatch(t, turn, "ok", .Local_Overflow) {return}
	if !ps_committed(t, prompt_host_step(h, {event = {op = .Progress, key = successor}}, 1001, false, {})) {return}
	before := prompt_host_view(h)
	engine := &h.engines.cur
	attempt, found := prompt_attempt(engine, successor)
	if !testing.expect(t, found) {return}
	view := prompt_view_of(&h.policy, h.head)
	result := rc.prepare(engine, &h.engines.next, engine.revision, &view, {now_ms = 1002},
	                     {id = h.head.revision + 1, op = .Heartbeat, key = successor, seq = attempt.last_seq + 1})
	testing.expect(t, result.status == .Applied && result.committed)
	later, has_later := prompt_attempt(&h.engines.next, successor)
	if !testing.expect(t, has_later) {return}
	testing.expect(t, later.last_heartbeat_ms == 1002 && later.last_progress_ms == attempt.last_progress_ms)
	testing.expect(t, later.launches == attempt.launches && h.engines.next.allowance_used == engine.allowance_used)
	testing.expect_value(t, prompt_host_view(h), before)
}

@(test)
prompt_observation_repair_bounds :: proc(t: ^testing.T) {
	observation_last_sequence(t)
	// The production path establishes the same immutable limit, candidate,
	// consumed allowance and one charge as the arithmetic rows below.
	path: [1100]u8
	root, ready := ps_root(t, path[:])
	if !ready {return}
	clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
	turn, setup := observation_setup(t, &clock, root)
	if !setup {return}
	defer observation_close(&turn)
	s, h := turn.session, turn.session.prompt.host
	oversized: [400]u8
	for &b in oversized {b = 'x'}
	if !observation_dispatch(t, &turn, string(oversized[:])) {return}
	if !ps_committed(t, prompt_host_step(h, {event = {op = .Prompt_Reject, key = turn.key}}, 1000, false, {})) {return}
	parked := prompt_host_view(h)
	observation_repair_preflight(t, h)
	testing.expect_value(t, prompt_host_view(h), parked)
	request := Prompt_Repair{id = 1, head = parked.revision, text = "ok", consent = true,
	                         boot = clock.boot, now_ms = 1000, grant = s.grant, renewal = 5}
	class, denied := prompt_host_repair(h, request)
	testing.expect_value(t, class, rp.Retry_Class.Fresh)
	testing.expect_value(t, denied.repair, rp.Repair_Deny.Unused_Renewal)
	testing.expect_value(t, prompt_host_view(h), parked)
	request.renewal = 0
	accepted_class, accepted := prompt_host_repair(h, request)
	if !testing.expect_value(t, accepted_class, rp.Retry_Class.Fresh) || !ps_committed(t, accepted) {return}
	retried := prompt_host_view(h)
	testing.expect(t, retried.revision == parked.revision + 1 && retried.charged == 1)
	testing.expect(t, h.policy.header.limit == 4 && retried.effective_limit == 4)
	class, _ = prompt_host_repair(h, request)
	testing.expect_value(t, class, rp.Retry_Class.Duplicate)
	testing.expect_value(t, prompt_host_view(h), retried)
	observation_heartbeat(t, &turn, accepted.record.issued[0])

	parent := rp.Rejected_Parent{rejection = .Local_Overflow, effects = .None_Outstanding,
	                             body = {0 = 1}, assembly = {0 = 2}, input_rev = 1, frame_bytes = 201}
	candidate := rp.Repair_Candidate{body = {0 = 3}, assembly = {0 = 4}, input_rev = 2, frame_bytes = 100}
	authority := rp.Repair_Authority{bound_grant = {0 = 1}, supplied_grant = {0 = 1}, consent = true, owner_ok = true}
	Row :: struct {used: u64, renewed: u32, deny: rp.Repair_Deny, limit: u32}
	for row in ([?]Row{{3, 0, .None, 4}, {3, 5, .Unused_Renewal, 0}, {4, 0, .Step_Limit, 0},
	                  {4, 4, .Bad_Renewal, 0}, {4, 5, .None, 5}, {4, 6, .None, 6},
	                  {4, 7, .Bad_Renewal, 0}, {5, 5, .Step_Limit, 0}, {max(u64), 6, .Step_Limit, 0}}) {
		bounds := rp.Repair_Bounds{final_limit = 200, scheduler_used = row.used, step_limit = 4,
		                           step_ceiling = 6, renewed_limit = row.renewed, max_replacements = 1,
		                           max_attempts = 2, revision_room = true}
		if row.used == max(u64) {bounds.monitor_charged = 1}
		testing.expect_value(t, rp.admit_repair(parent, candidate, authority, bounds), rp.Repair_Decision{row.deny, row.limit})
	}
	baseline := rp.Repair_Bounds{final_limit = 200, scheduler_used = 4, step_limit = 4, step_ceiling = 6,
	                             renewed_limit = 5, max_replacements = 1, attempt = 1, max_attempts = 2, revision_room = true}
	testing.expect_value(t, rp.admit_repair(parent, candidate, authority, baseline), rp.Repair_Decision{.None, 5})
	for expected in ([?]rp.Repair_Deny{.Scheduler_Stopped, .Allowance, .Attempts, .Revisions}) {
		bounds := baseline
		#partial switch expected {
		case .Scheduler_Stopped: bounds.scheduler_stopped = true
		case .Allowance: bounds.max_replacements = 0
		case .Attempts: bounds.attempt = bounds.max_attempts
		case .Revisions: bounds.revision_room = false
		}
		testing.expect_value(t, rp.admit_repair(parent, candidate, authority, bounds).deny, expected)
	}
}

@(private = "file")
observation_marker :: proc(t: ^testing.T, root: string) -> bool {
	leaf := strings.concatenate({root, "/h-0000000000000007/cancel"}, context.temp_allocator)
	return testing.expect(t, os.write_entire_file_from_string(leaf, "", {.Read_User, .Write_User}) == nil)
}

@(test)
prompt_observation_cancellation_sweep :: proc(t: ^testing.T) {
	Boundary :: enum {Control, Before_Issue, Running, Joined, Before_Settlement}
	for boundary in Boundary {
		path: [1100]u8
		root, ready := ps_root(t, path[:])
		if !ready {return}
		clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
		turn, setup := observation_setup(t, &clock, root)
		if !setup {return}
		defer observation_close(&turn)
		s, h := turn.session, turn.session.prompt.host
		if !observation_dispatch(t, &turn, "dispatch input") {return}
		if boundary == .Before_Issue && !observation_marker(t, root) {return}
		if boundary == .Running && !observation_hold(t, s) {return}
		job, issued := observation_issue(&turn)
		if !testing.expect(t, issued == (boundary != .Before_Issue)) {return}
		if boundary == .Running {
			reached := observation_ready(t, root)
			marked := reached && observation_marker(t, root)
			observation_release_gate(t, root)
			if !marked {return}
		}
		if issued {
			fr.effect_pool_join(s.pool, job)
			if boundary == .Joined && !observation_marker(t, root) {return}
			job.scalars = OBSERVATION_CLEAN
			observation_time(&clock, 1001)
			testing.expect(t, prompt_start(s))
			if boundary == .Before_Settlement && !observation_marker(t, root) {return}
		}
		observation_time(&clock, 1002)
		before := prompt_host_view(h)
		if boundary != .Control {
			sample, lost := current_sample(s)
			testing.expect(t, mon_adv_ok(s, advance(s, sample, {event = {op = .Poll}}, lost)))
		}
		if issued {testing.expect(t, prompt_settle(s, 0))}
		after := prompt_host_view(h)
		if boundary == .Control {
			testing.expect(t, after.phase == .Parked && after.terminal == .None)
		} else {
			testing.expect(t, after.terminal == .Cancelled && after.charged == 0 && after.launches == before.launches)
		}
	}
}

@(private = "file")
observation_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	text := string(PS_PLAN) if path == "plan" else "ok"
	bytes, err := make([]u8, len(text), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(bytes, text)
	return {status = .Ok, bytes = bytes, backing = bytes}
}

@(private = "file")
observation_sweep :: proc(t: ^testing.T, verb: string) {
	// Each failing allocator belongs to a single call. execute joins before
	// the fixture checks the selected history and retires the allocator.
	for n in 0 ..< 512 {
		path: [1100]u8
		root, ready := ps_root(t, path[:])
		if !ready {return}
		grant, configured := ps_grant(t, root)
		if !configured {return}
		clock := Observation_Clock{now = 1000, ok = true, boot = {0 = 9}}
		platform := Platform{ctx = &clock, now_ms = observation_now, boot_uuid = observation_boot, snapshot = observation_snapshot}
		req: Request
		kind: Parse_Kind
		if verb == "run" {
			req, kind = parse("run", {
				"--store", root, "--run-id", "7", "--stall-seconds", "5", "--max-replacements", "1",
				"--max-steps", "4", "--deadline-ms", "600000", "--prompt-limit", "200", "--retry-step-ceiling", "6",
				"--authorize-launch", "--claude", grant.executable, "--workdir", grant.working_dir,
				"--home", grant.home, "--model", grant.model, "plan",
			})
		} else {
			config := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 6,
			                        deadline_ms = 600000, prompt_limit = 200}
			h, reason := prompt_host_create(root, transmute([]u8)string(PS_PLAN), 7, clock.boot, 1000, grant, config, context.allocator)
			if !testing.expect_value(t, reason, st.Reason.None) {return}
			parked := ps_park(t, h)
			revision := fmt.tprintf("%d", prompt_host_view(h).revision)
			prompt_host_close(h)
			if !parked {return}
			req, kind = parse("resume", {
				"--store", root, "--run-id", "7", "--retry-prompt", "replacement", "--retry-id", "1",
				"--if-revision", revision, "--authorize-launch", "--claude", grant.executable,
				"--workdir", grant.working_dir, "--home", grant.home, "--model", grant.model,
			})
		}
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		out, err := new(Report)
		if !testing.expect(t, err == nil && out != nil) {return}
		fault := Ps_Failing{backing = context.allocator, left = n}
		execute(req, platform, {ps_failing, &fault}, out)
		free(out)
		log.infof("ordinal %s %d %s", verb, n, "injected" if fault.failed else "clean")

		selected := strings.concatenate({root, "/0000000000000007/journal"}, context.temp_allocator)
		if os.exists(selected) {
			h, reason := prompt_host_open(root, 7, context.allocator, &grant)
			if !testing.expectf(t, reason == .None && h != nil, "%s allocation %d left an unreadable selected history: %v", verb, n, reason) {
				return
			}
			view := prompt_host_view(h)
			dispatched := h.chain.dispatched if verb == "resume" else h.chain.claimed
			prompt_host_close(h)
			testing.expect(t, view.charged <= 1)
			if !fault.failed {
				want := u64(1) if verb == "resume" else 0
				testing.expect(t, view.charged == want && view.terminal != .None && view.revision >= 6 && dispatched)
			}
		} else {
			testing.expect(t, fault.failed && verb == "run", "only injected creation can lack a selected journal")
		}
		if !fault.failed {
			testing.expect(t, n > 0, "the sweep observed no allocations")
			return
		}
	}
	testing.expect(t, false, "the first uninjected attempt was outside the sweep")
}

@(test)
prompt_observation_run_and_repair_allocation_failures :: proc(t: ^testing.T) {
	observation_sweep(t, "run")
	observation_sweep(t, "resume")
}
