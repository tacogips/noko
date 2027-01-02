#+build darwin
#+test
package runhost

// The report reader over real private stores written by the production run
// path. Every mutation below damages only a file this fixture created.

import fr "../flowrun"
import rs "../runstate"
import sr "../sessionreport"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Seen :: struct {
	using bar: Bar_Ctx,
	root:      string,
	// Session status and execution count observed at each barrier.
	status:    [8]sr.Session_Status,
	execs:     [8]int,
	first:     [8]sr.Execution_Status,
	reasons:   [8]Report_Reason,
}

@(private = "file")
seen_hit :: proc(ctx: rawptr, point: Barrier_Point) {
	s := (^Seen)(ctx)
	// The receipt is not yet published at this point.
	if point == .Before_Initial_Receipt || s.n >= len(s.status) {return}
	owner, reason := session_report_read(s.root, 77, context.allocator)
	defer session_report_release(&owner)
	s.points[s.n], s.reasons[s.n] = point, reason
	if reason == .None {
		run := owner.runs[0]
		s.status[s.n], s.execs[s.n] = run.status, len(run.executions)
		if len(run.executions) > 0 {s.first[s.n] = run.executions[0].status}
	}
	s.n += 1
}

@(private = "file")
literal_run :: proc(t: ^testing.T, seen: ^Seen, root: string) {
	seen.root = root
	platform := Platform{
		ctx = seen, write = bar_write, snapshot = bar_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = seen_hit,
	}
	req, kind := parse_request("run", {"--store", root, "--run-id", "77", "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	testing.expect_value(t, execute(req, platform, context.allocator, &out), 0)
}

// Open descriptors at or below this fixture's store. Other tests use other
// roots, so their descriptors never change the count.
@(private = "file")
held_below :: proc(root: string) -> (n: int) {
	for fd in 0 ..< 4096 {
		path: [1024]u8
		if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {continue} // F_GETPATH
		if strings.has_prefix(string(cstring(rawptr(&path[0]))), root) {n += 1}
	}
	return
}

@(test)
report_reader_tracks_committed_transitions :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-report-XXXXXX")
	seen: Seen
	literal_run(t, &seen, root)
	Row :: struct {point: Barrier_Point, status: sr.Session_Status, execs: int, first: sr.Execution_Status}
	rows := []Row{
		{.After_Create, .Created, 0, .Running},
		{.After_Reserve, .Running, 0, .Running},
		{.After_Dispatch, .Running, 1, .Running},
		{.After_Receipt_Commit, .Completed, 1, .Completed},
	}
	testing.expect_value(t, seen.n, len(rows))
	for row, i in rows {
		testing.expect_value(t, seen.points[i], row.point)
		testing.expect_value(t, seen.reasons[i], Report_Reason.None)
		testing.expect_value(t, seen.status[i], row.status)
		testing.expect_value(t, seen.execs[i], row.execs)
		if row.execs > 0 {testing.expect_value(t, seen.first[i], row.first)}
	}
	owner, reason := session_report_read(root, 77, context.allocator)
	defer session_report_release(&owner)
	testing.expect_value(t, reason, Report_Reason.None)
	testing.expect(t, len(owner.runs) == 1 && owner.runs[0].workflow_id == "test")
	testing.expect(t, len(owner.runs) == 1 && len(owner.runs[0].executions) == 1 && owner.runs[0].executions[0].step_id == "start")
}

@(test)
report_reader_refuses_damage_and_drift :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-damage-XXXXXX")
	seen: Seen
	literal_run(t, &seen, root)

	// The count must see a descriptor, or a later match would prove nothing.
	held := held_below(root)
	control := posix.open(strings.clone_to_cstring(root, context.temp_allocator), {})
	testing.expect_value(t, held_below(root), held + 1)
	posix.close(control)
	testing.expect_value(t, held_below(root), held)

	_, missing := session_report_read(root, 78, context.allocator)
	testing.expect_value(t, missing, Report_Reason.Missing)
	_, invalid := session_report_read("relative", 77, context.allocator)
	testing.expect_value(t, invalid, Report_Reason.Invalid)

	other := strings.concatenate({root, "/unrelated"}, context.temp_allocator)
	other_c := strings.clone_to_cstring(other, context.temp_allocator)
	testing.expect(t, posix.mkdir(other_c, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	scan, sr_ := session_report_scan(root, true, "test", context.allocator)
	testing.expect(t, sr_ == .None && len(scan.runs) == 1)
	session_report_release(&scan)
	scan, sr_ = session_report_scan(root, true, "tes", context.allocator)
	testing.expect(t, sr_ == .None && len(scan.runs) == 0)
	session_report_release(&scan)

	receipt := strings.concatenate({root, "/h-000000000000004d/receipt"}, context.temp_allocator)
	receipt_c := strings.clone_to_cstring(receipt, context.temp_allocator)
	testing.expect(t, posix.chmod(receipt_c, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	_, policy := session_report_read(root, 77, context.allocator)
	testing.expect_value(t, policy, Report_Reason.Policy)
	testing.expect_value(t, held_below(root), held)
	_, scanned := session_report_scan(root, true, "none", context.allocator)
	testing.expect_value(t, scanned, Report_Reason.Policy)
	testing.expect_value(t, held_below(root), held)
	testing.expect(t, posix.chmod(receipt_c, {.IRUSR, .IWUSR}) == .OK)
	restored, again := session_report_read(root, 77, context.allocator)
	testing.expect_value(t, again, Report_Reason.None)
	session_report_release(&restored)
	testing.expect_value(t, held_below(root), held)

	// A new candidate between collection and confirmation is stale.
	owner: Report_Owner
	testing.expect_value(t, report_collect(&owner, {action = .Monitor, root = root}, context.allocator), Report_Reason.None)
	defer session_report_release(&owner)
	testing.expect_value(t, report_confirm(&owner, root), Report_Reason.None)
	// Whatever the live owner holds, a refused confirmation adds nothing to it.
	owned := held_below(root)
	host := strings.clone_to_cstring(strings.concatenate({root, "/h-0000000000000002"}, context.temp_allocator), context.temp_allocator)
	journal := strings.clone_to_cstring(strings.concatenate({root, "/0000000000000002"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.mkdir(host, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	// A host without its journal is a broken pair.
	testing.expect_value(t, report_confirm(&owner, root), Report_Reason.Corrupt)
	testing.expect_value(t, held_below(root), owned)
	testing.expect(t, posix.mkdir(journal, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, report_confirm(&owner, root), Report_Reason.Stale)
	testing.expect_value(t, held_below(root), owned)
	// Reads, refusals and confirmations close every pin.
	testing.expect_value(t, held_below(root), held)
}

@(test)
report_reader_survives_each_allocation_failure :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-alloc-XXXXXX")
	seen: Seen
	literal_run(t, &seen, root)
	held := held_below(root)
	finished := false
	for at in 1 ..= 200 {
		fa := Fail_Alloc_RH{fail_at = at}
		owner, reason := session_report_scan(root, false, "", mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		if fa.count < at {
			testing.expect_value(t, reason, Report_Reason.None)
			finished = true
		} else if reason != .None {
			testing.expect(t, owner.runs == nil)
		}
		session_report_release(&owner)
		testing.expectf(t, fa.live == 0, "allocation %d leaked %d blocks", at, fa.live)
		testing.expectf(t, held_below(root) == held, "allocation %d left a descriptor open", at)
		if finished {break}
	}
	testing.expect(t, finished)
}

// Production decisions for one literal step followed by one agent step. Every
// committed record passes through the report's own observer.
@(private = "file")
Seq :: struct {
	plan:       ^fr.Plan,
	head, next: ^rs.Workspace,
	col:        ^Report_Collector,
}

@(private = "file")
seq_open :: proc(t: ^testing.T, c: ^Seq, header: rs.Header) -> bool {
	source := `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`
	plan, code := fr.plan_compile(transmute([]u8)source, context.allocator)
	c^ = {plan = plan, head = new(rs.Workspace), next = new(rs.Workspace), col = new(Report_Collector)}
	if !testing.expect(t, code == .None && plan != nil) {return false}
	// Loss and Reconcile exist only under the version two contract.
	created := rs.create(c.head, plan, header) if header.monitored else rs.create_v2(c.head, plan, header)
	return testing.expect(t, created)
}

@(private = "file")
seq_close :: proc(c: ^Seq) {
	free(c.head)
	free(c.next)
	free(c.col)
	fr.plan_release(&c.plan)
}

@(private = "file")
seq_commit :: proc(t: ^testing.T, c: ^Seq, event: rs.Event, output := "", loc := #caller_location) -> (issued: rs.Key, ok: bool) {
	d := rs.prepare(c.head, c.plan, c.head.header.identity, c.head.revision, {now_ms = 2}, {event = event, payload = transmute([]u8)output}, c.next)
	testing.expect_value(t, d.status, rs.Status.Prepared, loc = loc) or_return
	testing.expect_value(t, d.record.event.op, event.op, loc = loc) or_return
	report_observe(c.col, d.record.revision, {}, &d.record)
	c.head, c.next = c.next, c.head
	return d.record.issued[0], true
}

// Settle the literal seed, then dispatch the agent attempt.
@(private = "file")
seq_agent :: proc(t: ^testing.T, c: ^Seq) -> (key: rs.Key, ok: bool) {
	seed := seq_commit(t, c, {op = .Reserve}) or_return
	seq_commit(t, c, {op = .Dispatch, key = seed}) or_return
	seq_commit(t, c, {op = .Complete, key = seed, outcome = .Success}) or_return
	key = seq_commit(t, c, {op = .Reserve}) or_return
	seq_commit(t, c, {op = .Dispatch, key = key}) or_return
	return key, true
}

@(private = "file")
seq_rows :: proc(t: ^testing.T, c: ^Seq, status: sr.Session_Status, want: []sr.Execution_Status, loc := #caller_location) {
	run: Report_Run
	reason := report_project(&run, 31, "repair", c.plan, c.head, c.head.revision, c.col, context.allocator)
	defer report_run_release(&run, context.allocator)
	testing.expect_value(t, reason, Report_Reason.None, loc = loc)
	testing.expect_value(t, run.status, status, loc = loc)
	testing.expect_value(t, len(run.executions), len(want), loc = loc)
	if len(run.executions) != len(want) {return}
	for row, i in run.executions {testing.expect_value(t, row.status, want[i], loc = loc)}
}

// Prompt repair needs a monitored run. Loss and Reconcile need an unmonitored
// version two run.
@(private = "file")
seq_header :: proc(prompt_retry: bool) -> rs.Header {
	return {
		identity = {run_id = 31, definition = {0 = 5}, policy = {0 = 6}},
		limit = 4, deadline_ms = 100000, stall_ms = 10, monitored = prompt_retry, prompt_retry = prompt_retry,
	}
}

@(test)
report_prompt_records_keep_the_rejected_attempt :: proc(t: ^testing.T) {
	c: Seq
	defer seq_close(&c)
	if !seq_open(t, &c, seq_header(true)) {return}
	old, ok := seq_agent(t, &c)
	if !ok {return}
	if _, ok = seq_commit(t, &c, {op = .Prompt_Reject, key = old}); !ok {return}
	seq_rows(t, &c, .Running, {.Completed, .Failed})
	// A head that does not hold the rejected attempt is refused.
	forged := c.col.items[1]
	forged.attempt += 1
	_, found := report_disposition(c.head, forged)
	testing.expect(t, !found)

	fresh, retried := seq_commit(t, &c, {op = .Prompt_Retry, key = old})
	if !retried {return}
	seq_rows(t, &c, .Running, {.Completed, .Failed})
	if _, ok = seq_commit(t, &c, {op = .Dispatch, key = fresh}); !ok {return}
	seq_rows(t, &c, .Running, {.Completed, .Failed, .Running})
	if _, ok = seq_commit(t, &c, {op = .Complete, key = fresh, outcome = .Success}, "answer"); !ok {return}
	seq_rows(t, &c, .Completed, {.Completed, .Failed, .Completed})
}

@(test)
report_parked_rejection_survives_a_stop :: proc(t: ^testing.T) {
	c: Seq
	defer seq_close(&c)
	if !seq_open(t, &c, seq_header(true)) {return}
	old, ok := seq_agent(t, &c)
	if !ok {return}
	if _, ok = seq_commit(t, &c, {op = .Prompt_Reject, key = old}); !ok {return}
	if _, ok = seq_commit(t, &c, {op = .Stop, reason = .Cancel}); !ok {return}
	seq_rows(t, &c, .Cancelled, {.Completed, .Failed})
}

@(test)
report_loss_and_reconcile_add_no_completion :: proc(t: ^testing.T) {
	c: Seq
	defer seq_close(&c)
	if !seq_open(t, &c, seq_header(false)) {return}
	key, ok := seq_agent(t, &c)
	if !ok {return}
	if _, ok = seq_commit(t, &c, {op = .Loss, key = key, outcome = .Lost}); !ok {return}
	seq_rows(t, &c, .Running, {.Completed, .Running})
	if _, ok = seq_commit(t, &c, {op = .Reconcile, key = key, outcome = .Failed}); !ok {return}
	testing.expect(t, !c.col.items[1].completed && !c.col.items[1].replaced)
	seq_rows(t, &c, .Failed, {.Completed, .Running})
}

// A real monitored run that committed no backend event has time-only or plain
// entries, as older builds wrote. Its logs rows stay absent. A head entry
// rewritten at the same revision changes only the chain tip.
@(test)
report_logs_confirmation_sees_same_revision_drift :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-report-events-XXXXXX")
	cap: Cap2
	args := pd_run_args(root, "97")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	req, kind := parse_request("run", tail[:])
	testing.expect(t, kind == .Ok && req.progress.enabled)
	out: Report
	_ = execute(req, pd_platform(&cap, pd_agent_snapshot), context.allocator, &out)
	activity_time_head(t, root, 97, 5)
	held := held_below(root)
	logs := Report_Args{action = .Logs, root = root, id = 97}

	owner: Report_Owner
	testing.expect_value(t, report_collect(&owner, logs, context.allocator), Report_Reason.None)
	defer session_report_release(&owner)
	testing.expect(t, len(owner.runs) == 1 && len(owner.stamps) == 1)
	if len(owner.runs) != 1 || len(owner.stamps) != 1 {return}
	for e in owner.runs[0].executions {testing.expect(t, !e.has_events && len(e.events) == 0)}
	testing.expect(t, owner.stamps[0].chain_tip != {})
	testing.expect_value(t, report_confirm(&owner, root), Report_Reason.None)
	activity_time_head(t, root, 97, 6)
	testing.expect_value(t, report_confirm(&owner, root), Report_Reason.Stale)
	testing.expect_value(t, held_below(root), held)

	finished := false
	for at in 1 ..= 200 {
		fa := Fail_Alloc_RH{fail_at = at}
		cut: Report_Owner
		reason := report_collect(&cut, logs, mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		if fa.count < at {
			testing.expect_value(t, reason, Report_Reason.None)
			finished = true
		} else if reason != .None {
			testing.expect(t, cut.runs == nil)
		}
		session_report_release(&cut)
		testing.expectf(t, fa.live == 0, "allocation %d leaked %d blocks", at, fa.live)
		testing.expectf(t, held_below(root) == held, "allocation %d left a descriptor open", at)
		if finished {break}
	}
	testing.expect(t, finished)
}
