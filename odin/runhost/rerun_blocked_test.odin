#+test
#+build darwin
package runhost

// Blocked rerun receipt over real local histories. The line is checked byte for
// byte, every visibility check is broken on its own and the recovery parent can
// be exported for the real CLI. No provider, network or ambient path is used.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

BLOCKED_ITEM_ONE :: "noko: workflow rerun: rerun_blocked step=1 wave=1 item=1 reason=latest_failed\n"

@(test)
rerun_blocked_line_is_bounded_and_fixed :: proc(t: ^testing.T) {
	buf: [BLOCKED_LINE_BYTES]u8
	line, ok := blocked_line(re.Blocker{{1, 1, 1}, .Latest_Failed}, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, line, BLOCKED_ITEM_ONE)

	line, ok = blocked_line(re.Blocker{{0, 0, 0}, .Latest_Revoked}, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, line, "noko: workflow rerun: rerun_blocked step=0 wave=0 item=0 reason=latest_revoked\n")

	top := max(u32)
	line, ok = blocked_line(re.Blocker{{top, top, top}, .Latest_Revoked}, buf[:])
	testing.expect(t, ok && len(line) <= BLOCKED_LINE_BYTES)
	testing.expect_value(t, line, "noko: workflow rerun: rerun_blocked step=4294967295 wave=4294967295 item=4294967295 reason=latest_revoked\n")

	// Every short buffer yields no line at all.
	for n in 0 ..< len(line) {
		short, fits := blocked_line(re.Blocker{{top, top, top}, .Latest_Revoked}, buf[:n])
		testing.expect(t, !fits && short == "")
	}
	for reason in re.Reason {
		if reason == .Latest_Failed || reason == .Latest_Revoked {continue}
		none, shown := blocked_line(re.Blocker{{1, 1, 1}, reason}, buf[:])
		testing.expect(t, !shown && none == "")
	}
}

@(test)
rerun_blocked_disclosure_needs_every_visibility_check :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, 1) {return}
	each := hist_step(&h, "each")
	req := Select_Request{
		root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = "end",
		disclose = true, has_grant = true, grant = derive_grant(),
	}
	want := re.Blocker{{each, 1, 1}, .Latest_Failed}

	// The public selection releases detail only when asked with the sealed grant.
	sel, status := rerun_select(req, context.allocator)
	testing.expect(t, sel == nil && status.reason == .Blocked)
	testing.expect_value(t, status.disclosure, want)
	quiet := req
	quiet.disclose = false
	_, status = rerun_select(quiet, context.allocator)
	testing.expect(t, status.reason == .Blocked && status.disclosure == re.Blocker{})
	missing := req
	missing.has_grant, missing.grant = false, {}
	_, status = rerun_select(missing, context.allocator)
	testing.expect(t, status.reason == .Blocked && status.disclosure == re.Blocker{})
	other := req
	other.grant.model = "m-2"
	_, status = rerun_select(other, context.allocator)
	testing.expect(t, status.reason == .Blocked && status.disclosure == re.Blocker{})

	// Break one input of the pinned check at a time.
	w := new(Select_Work)
	defer free(w)
	if !testing.expect_value(t, select_parent_open(&w.parent, req), st_none()) {return}
	defer select_parent_close(&w.parent)
	ad, qplan, code := admit_or_question(transmute([]u8)string(SELECT_PLAN), true, context.allocator)
	if !testing.expect(t, qplan == nil && code == "") {return}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	testing.expect(t, select_fold_init(&w.fold, plan, w.parent.header, false, .Ready, 0))
	if !testing.expect_value(t, select_replay(w, plan, nil, req).reason, Select_Reason.None) {return}
	_, blocked := select_resolve(&w.fold, hist_step(&h, "end"))
	if !testing.expect_value(t, blocked.reason, Select_Reason.Blocked) {return}
	testing.expect_value(t, select_disclose(w, plan, req, blocked, false), want)

	stale := req
	stale.token += 1
	testing.expect_value(t, select_disclose(w, plan, stale, blocked, false), re.Blocker{})

	chain := w.parent.data.chain
	w.parent.data.chain[0] ~= 1
	testing.expect_value(t, select_disclose(w, plan, req, blocked, false), re.Blocker{})
	w.parent.data.chain = chain
	w.parent.data.revision += 1
	testing.expect_value(t, select_disclose(w, plan, req, blocked, false), re.Blocker{})
	w.parent.data.revision -= 1

	kind := w.parent.info.kind
	for bad in ([]Binding_Kind{.Invalid, .Model, .Profile, .Monitored}) {
		w.parent.info.kind = bad
		testing.expect_value(t, select_disclose(w, plan, req, blocked, false), re.Blocker{})
	}
	w.parent.info.kind = kind

	top := max(u32)
	for who in ([]re.Instance{{top, 1, 1}, {each, top, 1}, {each, 0, 1}, {each, 1, top}, {each, 1, 2}, {each, 2, 1}}) {
		forged := blocked
		forged.blocking = who
		testing.expect_value(t, select_disclose(w, plan, req, forged, false), re.Blocker{})
	}
	for reason in ([]re.Reason{.Latest_Revoked, .Latest_Open, .Latest_Uncertain, .Missing, .Disordered}) {
		forged := blocked
		forged.blocked_by = reason
		testing.expect_value(t, select_disclose(w, plan, req, forged, false), re.Blocker{})
	}
	refused := blocked
	refused.reason = .Evidence
	testing.expect_value(t, select_disclose(w, plan, req, refused, false), re.Blocker{})

	// Owner loss before release suppresses the detail.
	testing.expect_value(t, select_disclose(w, plan, req, blocked, false), want)
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	testing.expect_value(t, select_disclose(w, plan, req, blocked, false), re.Blocker{})
}

// An ordinary agent producer with one successor, in two step spellings.
BLOCKED_LINEAR_PLAN :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"boom","kind":"agent"},{"id":"cp","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"boom"},{"id":"end","nodeId":"cp"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"each"}},{"fromStepId":"each","target":{"kind":"local","toStepId":"end"}}]}`
BLOCKED_RENAMED_PLAN :: `{"format":"noko-local-v1","id":"t","entryStepId":"s0","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"boom","kind":"agent"},{"id":"cp","kind":"pass"}],"steps":[{"id":"s0","nodeId":"seed"},{"id":"s1","nodeId":"boom"},{"id":"s2","nodeId":"cp"}],"transitions":[{"fromStepId":"s0","target":{"kind":"local","toStepId":"s1"}},{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2"}}]}`

Blocked_Shape :: struct {
	plan, producer, target: string,
	fail_item:              i32,
	wave, item:             u32,
}

BLOCKED_WAVE :: Blocked_Shape{SELECT_PLAN, "each", "after", 1, 1, 1}
BLOCKED_LINEAR :: Blocked_Shape{BLOCKED_LINEAR_PLAN, "each", "end", 0, 0, 0}
BLOCKED_RENAMED :: Blocked_Shape{BLOCKED_RENAMED_PLAN, "s1", "s2", 0, 0, 0}

// The recovery parent has item one failed and item zero fenced. The CLI gate
// also selects this test to export a linear parent by RERUN_BLOCKED_SHAPE.
@(test)
native_blocked_agent_wave_fixture :: proc(t: ^testing.T) {
	switch string(posix.getenv("RERUN_BLOCKED_SHAPE")) {
	case "":
		blocked_parent_check(t, BLOCKED_WAVE)
	case "linear":
		blocked_parent_check(t, BLOCKED_LINEAR)
	case "renamed":
		blocked_parent_check(t, BLOCKED_RENAMED)
	case:
		testing.fail_now(t, "unknown blocked fixture shape")
	}
}

@(test)
rerun_blocked_linear_failure_names_the_producer_under_both_spellings :: proc(t: ^testing.T) {
	blocked_parent_check(t, BLOCKED_LINEAR)
	blocked_parent_check(t, BLOCKED_RENAMED)
}

// Commit a settled parent whose producer reported an ordinary failure, with a
// confirmed receipt. With RERUN_BLOCKED_FIXTURE set, the same history is written
// under that private case directory so the real CLI can reopen it. The
// assertions run either way.
blocked_parent_check :: proc(t: ^testing.T, shape: Blocked_Shape) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	grant := derive_grant()
	exported := posix.getenv("RERUN_BLOCKED_FIXTURE")
	if exported != nil {
		dir := string(exported)
		grant.executable = strings.concatenate({dir, "/claude"}, context.temp_allocator)
		grant.working_dir = strings.concatenate({dir, "/wd"}, context.temp_allocator)
		grant.home = strings.concatenate({dir, "/home"}, context.temp_allocator)
		h.root = strings.concatenate({dir, "/store"}, context.temp_allocator)
	} else {
		h.root = fixture_store(t, &tmpl, "/rh-blocked-XXXXXX")
	}
	// The budget argument is a relative duration, never an absolute deadline.
	if !derive_hist_open_at(t, &h, grant, fr.native_now_ms(), 600_000, shape.plan) || !hist_run(t, &h, shape.fail_item) {return}
	testing.expect_value(t, h.head.terminal.cause, rs.Cause.Failed)
	testing.expect_value(t, h.head.terminal.uncertain_count, 0)
	_, status := rerun_select(Select_Request{
		root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = shape.target,
		disclose = true, has_grant = true, grant = grant,
	}, context.allocator)
	testing.expect_value(t, status.reason, Select_Reason.Blocked)
	testing.expect_value(t, status.disclosure, re.Blocker{{hist_step(&h, shape.producer), shape.wave, shape.item}, .Latest_Failed})
}

// A host that has been up for six days starts far past MAX_DEADLINE_MS. The
// last argument stays a duration, so the parent is admitted and reopens with
// its boot, time and grant identity intact.
@(test)
rerun_blocked_long_uptime_parent_reopens :: proc(t: ^testing.T) {
	UPTIME_MS :: u64(6 * 86_400_000)
	BUDGET_MS :: u64(600_000)
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	grant := derive_grant()
	h.root = fixture_store(t, &tmpl, "/rh-blocked-XXXXXX")
	if !derive_hist_open_at(t, &h, grant, UPTIME_MS, BUDGET_MS) || !hist_run(t, &h, 1) {return}
	testing.expect_value(t, h.head.terminal.cause, rs.Cause.Failed)

	info, decoded := decode_binding_info(h.binding_bytes[:])
	testing.expect(t, decoded)
	testing.expect_value(t, info.header, h.header)
	testing.expect_value(t, info.header.start_ms, UPTIME_MS)
	testing.expect_value(t, info.header.deadline_ms, BUDGET_MS)
	testing.expect_value(t, info.boot, arr16(1))
	testing.expect_value(t, info.fingerprint, grant_fingerprint(true, grant))

	// An absolute timestamp in the duration slot is not admissible.
	absolute := h.header
	absolute.deadline_ms = UPTIME_MS + BUDGET_MS
	testing.expect(t, rs.header_valid(h.header) && !rs.header_valid(absolute))

	// Selection reads the store again and replays the committed journal.
	each := hist_step(&h, "each")
	_, status := rerun_select(Select_Request{
		root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = "after",
		disclose = true, has_grant = true, grant = grant,
	}, context.allocator)
	testing.expect_value(t, status.disclosure, re.Blocker{{each, 1, 1}, .Latest_Failed})
}

@(test)
rerun_blocked_allocation_failures_release_no_stale_detail :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, 1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	each := hist_step(&h, "each")
	want := re.Blocker{{each, 1, 1}, .Latest_Failed}
	res: Derive_Outcome
	detailed := false
	for at in 1 ..= 24 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		c: Derive_Ctx
		out: Report
		res.disclosure = want
		code := rerun_derive(derive_request(&h, 150, "end"), derive_platform(&c), a, &out, &res)
		testing.expect(t, code == 1 && out.kind == .Error && !res.published)
		testing.expect_value(t, fa.live, 0)
		testing.expect(t, derive_names_absent(t, h.root, 150))
		if report_code(&out) == "rerun_blocked" {
			testing.expect(t, res.disclosure == want || res.disclosure == re.Blocker{})
			detailed = detailed || res.disclosure == want
		} else {
			testing.expect_value(t, res.disclosure, re.Blocker{})
		}
	}
	testing.expect(t, detailed)

	// A reused outcome keeps nothing from the previous refusal.
	c: Derive_Ctx
	out: Report
	res.disclosure = want
	testing.expect_value(t, rerun_derive(derive_request(&h, 151, "nosuch"), derive_platform(&c), context.allocator, &out, &res), 1)
	testing.expect_value(t, report_code(&out), "rerun_unknown_step")
	testing.expect_value(t, res.disclosure, re.Blocker{})
}
