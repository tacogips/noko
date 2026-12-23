#+test
#+build darwin
package runhost

// The observation path from the backend callback through the ring, the owner
// and a reopened chain, over a real private host directory. The producer clock
// is injected. No provider and no network is involved.

import "core:sys/posix"
import "core:testing"
import rp "../runprogress"
import st "../runstore"
import sv "../sessionview"

@(private = "file")
activity_test_ms: u64

@(private = "file")
activity_test_clock :: proc() -> sv.Event_Time {
	return sv.event_time_of(activity_test_ms)
}

@(private = "file")
activity_report_clock :: proc(ctx: rawptr) -> sv.Event_Time {
	return sv.event_time_of((^u64)(ctx)^)
}

// Bind one started live attempt of the fixture key.
@(private = "file")
activity_bind :: proc(fx: ^Pg_Fixture) {
	m := fx.s.mon
	m.live = Live {
		active = true,
		bound = rp.Bound{live = true, dispatched = true, started = true, generation = 5, key = fx.key},
	}
	m.live.env.key = fx.key
	ring_reset(&m.ring, 5, fx.key)
	m.ring.clock = activity_test_clock
}

@(private = "file")
activity_start :: proc(t: ^testing.T) -> ^Pg_Fixture {
	fx := pg_new(t)
	pg_arm(t, fx)
	fx.s.stamp = {identity = fx.header.identity, revision = 1, digest = pg_digest(1)}
	activity_bind(fx)
	return fx
}

@(test)
activity_callback_times_survive_reopen_as_the_maximum :: proc(t: ^testing.T) {
	fx := activity_start(t)
	defer pg_free(fx)
	m := fx.s.mon
	// Arrival order differs from time order. Liveness and ignored classes count.
	activity_test_ms = 500
	progress_emit_evidence(&m.ring, 7, .Output, 4)
	activity_test_ms = 900
	progress_emit_evidence(&m.ring, 7, .Warning, 0)
	activity_test_ms = 300
	progress_emit_evidence(&m.ring, 7, .Usage, 0)
	mon_drain(&fx.s, 100)
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{true, 900})

	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1] = pg_digest(1)
	pg_append(t, fx, pg_reserve_record(fx), &digests[2])
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{})
	testing.expect(t, m.chain.observed && m.chain.observed_ms == 900)
	// A record without a new observation keeps the version one entry.
	pg_append(t, fx, pg_poll_record(fx, 3), &digests[3])

	progress_release(&fx.s)
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.None)
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 3), st.Reason.None)
	testing.expect(t, fx.s.mon.chain.observed && fx.s.mon.chain.observed_ms == 900)
	// Only the selected prefix counts.
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 2), st.Reason.None)
	testing.expect_value(t, fx.s.mon.chain.observed_ms, u64(900))
}

@(test)
activity_gap_loss_and_stale_events_add_no_time :: proc(t: ^testing.T) {
	fx := activity_start(t)
	defer pg_free(fx)
	m := fx.s.mon
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 4, key = fx.key, seq = 1, text_len = 1, at = {true, 999}}))
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 1, text_len = 1, at = {true, 100}}))
	mon_drain(&fx.s, 1)
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{true, 100})
	// The batch with a repeated sequence is discarded whole.
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 2, text_len = 1, at = {true, 200}}))
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 2, text_len = 1, at = {true, 300}}))
	mon_drain(&fx.s, 2)
	testing.expect(t, m.live.closed)
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{true, 100})
	// A closed attempt admits nothing more.
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 3, text_len = 1, at = {true, 400}}))
	mon_drain(&fx.s, 3)
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{true, 100})

	// A lost ring discards its batch.
	activity_bind(fx)
	activity_test_ms = 700
	for _ in 0 ..= PROGRESS_RING {
		progress_emit_evidence(&m.ring, 7, .Output, 1)
	}
	mon_drain(&fx.s, 4)
	testing.expect(t, m.live.closed)
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{})
}

@(test)
activity_retry_freezes_bytes_and_replacement_takes_no_time :: proc(t: ^testing.T) {
	fx := activity_start(t)
	defer pg_free(fx)
	m := fx.s.mon
	d2, d3: st.Digest
	pg_append(t, fx, pg_reserve_record(fx), &d2)
	m.live.pending_at = {true, 400}
	poll := pg_poll_record(fx, 3)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms}, poll), st.Reason.None)
	// The published entry is not selected before its append, so its time does
	// not count at the committed head.
	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1], digests[2] = pg_digest(1), d2
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, m, digests[:], 2), st.Reason.None)
	testing.expect(t, !m.chain.observed)
	// A newer observation between the attempts does not change the bytes.
	m.live.pending_at = {true, 500}
	pg_append(t, fx, poll, &d3)
	testing.expect_value(t, m.chain.observed_ms, u64(400))
	testing.expect_value(t, m.live.pending_at, sv.Event_Time{true, 500})

	// Another key, such as a replacement, never receives the pending time.
	other := st.Evidence{key = test_key(2), digest = pg_digest(55)}
	progress_stamp_time(m, &other)
	testing.expect(t, !other.observed)
}

// A real monitored run whose agent executable is missing commits no backend
// event, so the confirmed report is unknown. An absent run is told apart from
// a damaged one and an ordinary store path is never created.
@(test)
activity_read_of_real_runs_without_events_is_unknown :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-activity-run-XXXXXX")
	cap: Cap2
	args := pd_run_args(root, "94")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	req, kind := parse_request("run", tail[:])
	testing.expect(t, kind == .Ok && req.progress.enabled)
	out: Report
	_ = execute(req, pd_platform(&cap, pd_agent_snapshot), context.allocator, &out)
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal)

	now := u64(1_000_000)
	report := session_activity_read(root, 94, activity_report_clock, &now)
	testing.expect_value(t, report.code, sv.Code.Ok)
	testing.expect(t, !report.absent && !report.age_known && report.activity == .Unknown)
	testing.expect(t, report.view.id == 94 && len(report.view.terminal) != 0 && !report.view.observed)

	missing := session_activity_read(root, 95, activity_report_clock, &now)
	testing.expect(t, missing.code == .Missing && missing.absent)
	testing.expect(t, missing.view == {} && missing.activity == .Unknown)
}

// Rewrite the head entry of a confirmed monitored run with one observed time.
// Nothing commits to the bytes of the head entry, so the chain stays confirmed.
@(private)
activity_time_head :: proc(t: ^testing.T, root: string, id, ms: u64) {
	root_fd, device, _, wr := walk_root(root)
	testing.expect_value(t, wr, st.Reason.None)
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host, hr := open_named_dir(root_fd, string(name[:]))
	testing.expect_value(t, hr, st.Reason.None)
	defer close_fd(host)
	ctx := new(Progress_Ctx)
	defer free(ctx)
	_, summary, status := st.committed(root_fd, id, observe = observe_progress, observe_ctx = ctx)
	testing.expect_value(t, status.reason, st.Reason.None)
	nbuf: [PROGRESS_NAME_BYTES]u8
	entry := progress_evidence_name(&nbuf, summary.revision, ctx.digests[summary.revision])
	bytes: [st.EVIDENCE_TIMED_BYTES]u8
	n, r := read_private_file(host, entry, bytes[:], 0, device)
	testing.expect_value(t, r, st.Reason.None)
	e, _, ok := st.evidence_decode(bytes[:n])
	testing.expect(t, ok)
	e.observed, e.observed_ms = true, ms
	size, _ := st.evidence_bytes(e, &bytes)
	testing.expect_value(t, size, st.EVIDENCE_TIMED_BYTES)
	cbuf, named := name_buffer(entry)
	testing.expect(t, named && posix.unlinkat(posix.FD(host), cname_of(&cbuf), {}) == .OK)
	testing.expect_value(t, write_immutable(host, entry, bytes[:size], device), st.Reason.None)
}

// The inclusive limits through the confirmed read of a real store that is
// reopened for every report, with an injected report clock.
@(test)
activity_read_of_a_reopened_store_applies_the_inclusive_limits :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-activity-limits-XXXXXX")
	cap: Cap2
	args := pd_run_args(root, "96")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	req, kind := parse_request("run", tail[:])
	testing.expect(t, kind == .Ok && req.progress.enabled)
	out: Report
	_ = execute(req, pd_platform(&cap, pd_agent_snapshot), context.allocator, &out)
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal)

	AT :: u64(1_000_000)
	activity_time_head(t, root, 96, AT)
	Row :: struct {
		now, age: u64,
		want:     sv.Activity,
	}
	rows := [?]Row{
		{AT - 1, 0, .Active}, // a future event
		{AT, 0, .Active},
		{AT + 29999, 29999, .Active},
		{AT + 30000, 30000, .Active},
		{AT + 30001, 30001, .Quiet},
		{AT + 179999, 179999, .Quiet},
		{AT + 180000, 180000, .Quiet},
		{AT + 180001, 180001, .Stalled_Suspect},
		{AT + 2147483647, 2147483647, .Stalled_Suspect},
		{AT + 2147483648, 2147483648, .Stalled_Suspect},
	}
	for row in rows {
		now := row.now
		report := session_activity_read(root, 96, activity_report_clock, &now)
		testing.expect_value(t, report.code, sv.Code.Ok)
		testing.expect(t, report.view.observed && report.view.observed_ms == AT && report.age_known)
		testing.expect_value(t, report.age_ms, row.age)
		testing.expect_value(t, report.activity, row.want)
	}
	// A missing clock is unknown and never an age of zero.
	blind := session_activity_read(root, 96, nil)
	testing.expect(t, blind.code == .Ok && blind.view.observed && !blind.age_known && blind.activity == .Unknown)

	// Zero is a stored time and the largest clock keeps its whole age.
	activity_time_head(t, root, 96, 0)
	latest := sv.TIME_MS_MAX
	report := session_activity_read(root, 96, activity_report_clock, &latest)
	testing.expect(t, report.code == .Ok && report.view.observed && report.age_known)
	testing.expect_value(t, report.age_ms, sv.TIME_MS_MAX)
	testing.expect_value(t, report.activity, sv.Activity.Stalled_Suspect)
}
