#+test
#+build darwin
package runhost

// Focused tests for the live monitored turn (R3-F1). They use the real store,
// the real coordinator and the real effect pool. The agent executable is a
// missing local path, so no provider and no network is ever involved. Stall
// and replacement against a live synthetic provider belong to the process lane.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"

@(private)
pd_agent_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	_ = ctx
	_ = path
	src := transmute([]u8)string(
		`{"format":"noko-local-v1","id":"agent","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"a","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"a"}}]}`,
	)
	buf, err := make([]u8, len(src), a)
	if err != nil {
		return {status = .Out_Of_Memory}
	}
	copy(buf, src)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private)
pd_platform :: proc(cap: ^Cap2, snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot) -> Platform {
	return Platform {
		ctx = cap, write = cap2_write, snapshot = snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
}

@(private)
pd_run_args :: proc(root, run_id: string) -> [21]string {
	return {
		"--store", root, "--run-id", run_id, "--max-steps", "4", "--deadline-ms", "60000",
		"--authorize-launch", "--claude", "/nonexistent/noko-fixture-claude", "--workdir", "/tmp",
		"--home", "/tmp", "--model", "m-1", "--stall-seconds", "5", "--max-replacements", "1",
	}
}

// A literal-only plan has no agent turn to monitor. The opt-in is refused
// before any store entry is created, so a later status finds nothing.
@(test)
monitored_run_refuses_plan_without_one_agent :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-monitor-plan-XXXXXX")
	cap: Cap2
	args := pd_run_args(root, "91")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	req, kind := parse_request("run", tail[:])
	testing.expect(t, kind == .Ok && req.progress.enabled)
	out: Report
	code := execute(req, pd_platform(&cap, bar_snapshot), context.allocator, &out)
	testing.expect(t, code != 0 && out.kind == .Error && report_code(&out) == "unsupported")
	status_req, skind := parse_request("status", {"--store", root, "--run-id", "91"})
	testing.expect(t, skind == .Ok)
	sout: Report
	_ = execute(status_req, pd_platform(&cap, bar_snapshot), context.allocator, &sout)
	testing.expect(t, sout.kind == .Error)
}

// One real monitored run. The claim rides on the dispatch record, the missing
// executable never starts, and the turn is settled as unknown. A fresh open of
// the same store must replay the evidence chain against the committed history.
@(test)
monitored_agent_run_settles_and_reopens :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-monitor-run-XXXXXX")
	cap: Cap2
	args := pd_run_args(root, "92")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	req, kind := parse_request("run", tail[:])
	testing.expect(t, kind == .Ok && req.progress.enabled)
	out: Report
	_ = execute(req, pd_platform(&cap, pd_agent_snapshot), context.allocator, &out)
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal)
	testing.expect(t, out.view.terminal.cause != .Succeeded && out.view.terminal.cause != .None)
	status_req, skind := parse_request("status", {"--store", root, "--run-id", "92"})
	testing.expect(t, skind == .Ok)
	sout: Report
	_ = execute(status_req, pd_platform(&cap, pd_agent_snapshot), context.allocator, &sout)
	testing.expect(t, sout.kind == .View_Report && sout.view.has_terminal)
	testing.expect(t, sout.view.terminal.cause == out.view.terminal.cause)
	testing.expect(t, sout.view.revision == out.view.revision)
}

@(private)
pd_session :: proc() -> ^Session {
	s := new(Session)
	m := new(Progress_State)
	s.mon = m
	s.progress_on = true
	key := test_key()
	m.live = Live {
		active = true,
		bound = rp.Bound{live = true, dispatched = true, started = true, generation = 5, key = key},
	}
	ring_reset(&m.ring, 5, key)
	return s
}

@(private)
pd_free :: proc(s: ^Session) {
	free(s.mon)
	free(s)
}

// Typed evidence only. Output moves the coalesced progress flag. A stale
// generation or key uses no sequence. A gap closes admission for the attempt.
@(test)
evidence_admission_fences_stale_and_gapped_envelopes :: proc(t: ^testing.T) {
	s := pd_session()
	defer pd_free(s)
	m := s.mon
	key := test_key()
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = key, seq = 1, text_len = 3}))
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 4, key = key, seq = 2, text_len = 3}))
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = test_key(9), seq = 2, text_len = 3}))
	testing.expect(t, ring_push(&m.ring, {kind = .Snapshot, generation = 5, key = key, seq = 2, text_len = 9}))
	mon_drain(s, 100)
	testing.expect(t, m.live.pending_output && !m.live.closed)
	testing.expect_value(t, m.live.bound.last_seq, u64(2))
	testing.expect_value(t, m.live.live_ms, u64(100))
	// A repeated sequence is a gap in the authenticated stream.
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = key, seq = 2, text_len = 1}))
	mon_drain(s, 101)
	testing.expect(t, m.live.closed)
	testing.expect_value(t, m.live.bound.last_seq, u64(2))
}

@(test)
empty_output_and_non_output_never_move_progress :: proc(t: ^testing.T) {
	s := pd_session()
	defer pd_free(s)
	m := s.mon
	key := test_key()
	kinds := [4]rp.Kind{.Warning, .Usage, .Snapshot, .Output}
	for k, i in kinds {
		testing.expect(t, ring_push(&m.ring, {kind = k, generation = 5, key = key, seq = u64(i + 1), text_len = 0}))
	}
	mon_drain(s, 50)
	testing.expect(t, !m.live.pending_output && !m.live.closed)
	testing.expect_value(t, m.live.bound.last_seq, u64(4))
}

@(test)
evidence_ring_overflow_closes_admission_without_growing :: proc(t: ^testing.T) {
	s := pd_session()
	defer pd_free(s)
	m := s.mon
	key := test_key()
	for i in 0 ..< PROGRESS_RING {
		testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = key, seq = u64(i + 1), text_len = 1}))
	}
	testing.expect(t, !ring_push(&m.ring, {kind = .Output, generation = 5, key = key, seq = 99, text_len = 1}))
	testing.expect(t, ring_lost(&m.ring))
	mon_drain(s, 10)
	testing.expect(t, m.live.closed)
}

@(test)
sink_emits_bound_class_and_one_started_token :: proc(t: ^testing.T) {
	ring: Evidence_Ring
	key := test_key()
	ring_reset(&ring, 3, key)
	progress_emit_evidence(&ring, 7, .Output, 4)
	progress_emit_evidence(&ring, 7, .Warning, 0)
	progress_emit_evidence(&ring, 0, .Output, 4) // an unbound token emits nothing
	a, ok := ring_pop(&ring)
	testing.expect(t, ok && a.kind == .Output && a.generation == 3 && a.key == key && a.seq == 1 && a.text_len == 4)
	b, ok2 := ring_pop(&ring)
	testing.expect(t, ok2 && b.kind == .Warning && b.seq == 2)
	_, ok3 := ring_pop(&ring)
	testing.expect(t, !ok3)
	testing.expect(t, !ring_started(&ring, 7))
	progress_emit_start(&ring, 7)
	testing.expect(t, ring_started(&ring, 7) && !ring_started(&ring, 8) && !ring_started(&ring, 0))
}

@(test)
request_commitment_binds_every_intent_field :: proc(t: ^testing.T) {
	key := test_key()
	base := rc.Request{id = 4, op = .Progress, key = key, seq = 2, progress = .Output}
	want := request_commit(base)
	testing.expect(t, request_commit(base) == want)
	changed := base
	changed.id = 5
	testing.expect(t, request_commit(changed) != want)
	changed = base
	changed.seq = 3
	testing.expect(t, request_commit(changed) != want)
	changed = base
	changed.key = test_key(2)
	testing.expect(t, request_commit(changed) != want)
	changed = base
	changed.op = .Heartbeat
	changed.progress = .None
	testing.expect(t, request_commit(changed) != want)
	// Grant and charge references are fresh, nonzero and never equal.
	g := auth_ref(1, 4, key, 1, 9, 12)
	c := auth_ref(2, 4, key, 1, 9, 12)
	testing.expect(t, g != 0 && c != 0 && g != c)
	testing.expect(t, auth_ref(1, 5, key, 1, 9, 12) != g)
	testing.expect(t, auth_ref(1, 4, key, 1, 9, 13) != g)
	testing.expect(t, auth_ref(1, 4, test_key(2), 1, 9, 12) != g)
	testing.expect(t, input_revision("a") != 0 && input_revision("a") != input_revision("b"))
}

@(test)
joined_worker_outcome_never_hides_an_unknown_effect :: proc(t: ^testing.T) {
	testing.expect_value(t, mon_outcome({outcome = .Success, effects = .None_Outstanding}, true), rs.Outcome.Success)
	// An unverified success is never published.
	testing.expect_value(t, mon_outcome({outcome = .Success, effects = .None_Outstanding}, false), rs.Outcome.Lost)
	testing.expect_value(t, mon_outcome({outcome = .Failed, effects = .Unknown}, false), rs.Outcome.Lost)
	testing.expect_value(t, mon_outcome({outcome = .Refused, effects = .None_Outstanding}, false), rs.Outcome.Failed)
	testing.expect_value(t, mon_outcome({outcome = .Timeout, effects = .None_Outstanding}, false), rs.Outcome.Timeout)
	testing.expect_value(t, mon_outcome({outcome = .Cancelled, effects = .None_Outstanding}, false), rs.Outcome.Cancelled)
}

// Unsupported opt-in shapes are refused before creation.
@(test)
plan_admission_for_monitored_runs :: proc(t: ^testing.T) {
	testing.expect(t, !progress_plan_ok(nil))
	literal, code := fr.plan_compile(transmute([]u8)string(
		`{"format":"noko-local-v1","id":"m","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"t"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
	), context.allocator)
	testing.expect(t, code == .None)
	testing.expect(t, !progress_plan_ok(literal))
	fr.plan_release(&literal)
	one, code2 := fr.plan_compile(transmute([]u8)string(
		`{"format":"noko-local-v1","id":"a","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"a","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"a"}}]}`,
	), context.allocator)
	testing.expect(t, code2 == .None)
	testing.expect(t, progress_plan_ok(one))
	fr.plan_release(&one)
	header := rs.Header {
		identity = {run_id = 1, definition = arr32(1), policy = arr32(2)},
		limit = 3, start_ms = 1, deadline_ms = 100, stall_ms = 5, monitored = true,
	}
	binding, bok := build_binding_v4(header, arr16(1), arr32(3))
	testing.expect(t, bok)
	testing.expect(t, progress_mode_ok(binding[:], header))
	plain := header
	plain.monitored = false
	testing.expect(t, !progress_mode_ok(binding[:], plain))
	legacy, lok := build_binding(plain, arr16(1), arr32(3))
	testing.expect(t, lok && progress_mode_ok(legacy[:], plain) && !progress_mode_ok(legacy[:], header))
}
