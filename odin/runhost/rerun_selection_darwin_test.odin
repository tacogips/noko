#+test
#+build darwin
package runhost

// Selection over real local histories. Each parent is a committed journal
// written through the production prepare, append and result staging paths with
// a confirmed receipt. No process, provider or network is involved.

import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

SELECT_PLAN :: `{"format":"noko-local-v1","id":"sel","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"},{"id":"after","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}},{"fromStepId":"end","target":{"kind":"local","toStepId":"after"}}]}`

SELECT_PARENT :: 41
SELECT_JOINED :: `["l\"eft","right"]`

Hist :: struct {
	root:          string,
	root_fd:       i32,
	device, inode: u64,
	owner:         st.Owner,
	token:         u64,
	host:          i32,
	plan:          ^fr.Plan,
	header:        rs.Header,
	binding:       st.Binding,
	binding_bytes: [BINDING_BYTES]u8,
	head, scratch: ^rs.Workspace,
	stamp:         st.Stamp,
	ctx:           Result_Ctx,
	clock:         u64,
}

hist_payload :: proc(key: rs.Key) -> string {
	return "l\"eft" if key.ticket.item == 0 else "right"
}

hist_open :: proc(t: ^testing.T, h: ^Hist, buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	h.root = fixture_store(t, buf, "/rh-select-XXXXXX")
	reason: st.Reason
	h.root_fd, h.device, h.inode, reason = walk_root(h.root)
	if !testing.expect_value(t, reason, st_none()) {return false}
	status: st.Status
	h.token, status = st.acquire(&h.owner, h.root_fd, h.device, h.inode)
	if !testing.expect(t, status.reason == .None && h.token != 0) {return false}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(SELECT_PARENT)
	copy(name[2:], hex[:])
	h.host, reason = make_host_dir(h.root_fd, string(name[:]))
	if !testing.expect_value(t, reason, st_none()) {return false}
	source := transmute([]u8)string(SELECT_PLAN)
	fp, boot := arr32(1), arr16(1)
	h.header = rs.Header{
		identity = {run_id = SELECT_PARENT, definition = sha256(source), policy = policy_digest(fp, boot, 16, 1000, 100000, 0)},
		limit = 16, start_ms = 1000, deadline_ms = 100000,
	}
	built: bool
	h.binding_bytes, built = build_binding(h.header, boot, fp)
	if !testing.expect(t, built) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "source", source, h.device), st_none()) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "binding", h.binding_bytes[:], h.device), st_none()) {return false}
	code: fr.Code
	h.plan, code = fr.plan_compile(source, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return false}
	h.binding = st.Binding{plan = h.plan, identity = h.header.identity}
	h.head, h.scratch = new(rs.Workspace), new(rs.Workspace)
	created: st.Commit_Result
	created, h.stamp = st.create(&h.owner, h.token, h.header, h.binding, h.head)
	h.ctx = Result_Ctx{host_fd = h.host, device = h.device, identity = h.header.identity}
	h.clock = 1001
	return testing.expect_value(t, created.status.reason, st_none())
}

hist_close :: proc(h: ^Hist) {
	if h.owner.live {st.close(&h.owner, h.token)}
	if h.plan != nil {fr.plan_release(&h.plan)}
	free(h.head)
	free(h.scratch)
	close_fd(h.host)
	close_fd(h.root_fd)
}

hist_commit :: proc(t: ^testing.T, h: ^Hist, cmd: rs.Command, d: rs.Decision) -> bool {
	rec := d.record
	if rec.event.op == .Complete && rec.event.outcome == .Success && fr.plan_node_kind(h.plan, rec.event.key.ticket.step) == .Agent {
		if !testing.expect_value(t, rec.closed_count, u32(1)) {return false}
		if !testing.expect_value(t, stage_result(&h.ctx, rec.event.key, rec.closed[0].output, cmd.payload), st_none()) {return false}
	}
	result, next := st.append(&h.owner, h.token, h.stamp, h.head, h.binding, {now_ms = h.clock}, cmd, rec, result_reader, &h.ctx, h.scratch)
	if !testing.expect_value(t, result.status.reason, st_none()) {return false}
	h.stamp = next
	h.head, h.scratch = h.scratch, h.head
	h.clock += 1
	return true
}

// Drive to a terminal state. Wave items are reserved together and the last
// reserved one is handled first, so completions arrive in reverse. A failing
// item index fails that item.
hist_run :: proc(t: ^testing.T, h: ^Hist, fail_item: i32) -> bool {
	for h.head.terminal.cause == .None {
		reserve := rs.Command{event = {op = .Reserve}}
		d := rs.prepare(h.head, h.plan, h.header.identity, h.head.revision, {now_ms = h.clock}, reserve, h.scratch)
		if d.status == .Prepared {
			if !hist_commit(t, h, reserve, d) {return false}
			continue
		}
		if !testing.expect(t, h.head.active_n > 0) {return false}
		entry := h.head.active[h.head.active_n - 1]
		cmd := rs.Command{event = {op = .Dispatch, key = entry.key}}
		if entry.phase == .Dispatched {
			cmd.op, cmd.outcome = .Complete, .Success
			if fr.plan_node_kind(h.plan, entry.key.ticket.step) == .Agent {
				if i32(entry.key.ticket.item) == fail_item {
					cmd.outcome = .Failed
				} else {
					cmd.payload = transmute([]u8)hist_payload(entry.key)
				}
			}
		}
		d = rs.prepare(h.head, h.plan, h.header.identity, h.head.revision, {now_ms = h.clock}, cmd, h.scratch)
		if !testing.expect_value(t, d.status, rs.Status.Prepared) {return false}
		if !hist_commit(t, h, cmd, d) {return false}
	}
	data := Receipt_Data{binding = h.binding_bytes, revision = h.stamp.revision, chain = h.stamp.digest, run_id = SELECT_PARENT, terminal = h.head.terminal}
	bytes, encoded := encode_receipt(data)
	if !testing.expect(t, encoded) {return false}
	return testing.expect_value(t, write_immutable(h.host, "receipt", bytes[:], h.device), st_none())
}

hist_select :: proc(h: ^Hist, step: string) -> (^Selection, Select_Status) {
	return rerun_select(Select_Request{root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = step}, context.allocator)
}

hist_step :: proc(h: ^Hist, id: string) -> u32 {
	step, _ := select_step(h.plan, id)
	return step
}

@(test)
selection_resolves_join_worker_entry_and_downstream_from_real_history :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, h.head.terminal.cause, rs.Cause.Succeeded)

	// The join carries both worker results in declaration order and keeps two
	// distinct source keys even though item 1 completed first.
	join, status := hist_select(&h, "end")
	if !testing.expect_value(t, status.reason, Select_Reason.None) || !testing.expect(t, join != nil) {return}
	defer selection_release(&join, context.allocator)
	testing.expect_value(t, join.kind, rs.Seed_Kind.Ready)
	testing.expect_value(t, join.form, Input_Form.Joined)
	testing.expect_value(t, join.step, hist_step(&h, "end"))
	testing.expect_value(t, join.count, u32(2))
	testing.expect_value(t, string(join.input[:join.input_len]), SELECT_JOINED)
	testing.expect_value(t, join.origins[0].key.ticket.item, u32(0))
	testing.expect_value(t, join.origins[1].key.ticket.item, u32(1))
	testing.expect(t, join.origins[0].key != join.origins[1].key && join.origins[0].ref != join.origins[1].ref)
	testing.expect_value(t, join.parent, u64(SELECT_PARENT))
	testing.expect_value(t, join.revision, h.stamp.revision)
	testing.expect_value(t, join.chain, h.stamp.digest)
	testing.expect(t, !join.parent_derived)
	testing.expect_value(t, join.n_verified, u32(2))
	// The join and everything after it is invalidated, the producers are not.
	testing.expect(t, join.invalidated[hist_step(&h, "end")] && join.invalidated[hist_step(&h, "after")])
	testing.expect(t, !join.invalidated[hist_step(&h, "each")] && !join.invalidated[hist_step(&h, "start")])

	// Fresh deliveries per child, ordered, and never for the parent itself.
	out: [fr.MAX_ITEMS]re.Delivery
	n, ok := selection_deliveries(join, 99, out[:])
	testing.expect(t, ok && n == 2 && out[0].slot == 0 && out[1].slot == 1 && out[0].child == 99 && out[0].source == SELECT_PARENT)
	testing.expect_value(t, out[0].origin.attempt.ref_digest, join.origins[0].ref.hash)
	_, same := selection_deliveries(join, SELECT_PARENT, out[:])
	testing.expect(t, !same)

	// A checked lineage seals and builds the derived binding through the hook.
	l := Lineage{child = 99, definition = arr32(4), boot = arr16(5), grant = arr32(6), limit = 16, start_ms = 1000, deadline_ms = 5000}
	testing.expect(t, selection_lineage(join, &l))
	_, _, built := derived_binding_build(l)
	testing.expect(t, built)

	// The step after the join carries the same exact joined output.
	after, after_status := hist_select(&h, "after")
	if !testing.expect_value(t, after_status.reason, Select_Reason.None) || !testing.expect(t, after != nil) {return}
	defer selection_release(&after, context.allocator)
	testing.expect_value(t, after.form, Input_Form.Joined)
	testing.expect_value(t, after.count, u32(2))
	testing.expect_value(t, string(after.input[:after.input_len]), SELECT_JOINED)
	testing.expect(t, after.origins == join.origins)
	testing.expect(t, !after.invalidated[hist_step(&h, "end")] && after.invalidated[hist_step(&h, "after")])

	// A worker regenerates the whole wave from its verified literal trigger.
	worker, worker_status := hist_select(&h, "each")
	if !testing.expect_value(t, worker_status.reason, Select_Reason.None) || !testing.expect(t, worker != nil) {return}
	defer selection_release(&worker, context.allocator)
	testing.expect_value(t, worker.kind, rs.Seed_Kind.Wave)
	testing.expect_value(t, worker.step, hist_step(&h, "start"))
	testing.expect_value(t, worker.form, Input_Form.Empty)
	testing.expect_value(t, worker.count, u32(0))
	testing.expect_value(t, worker.n_verified, u32(1))
	testing.expect(t, worker.invalidated[hist_step(&h, "each")] && worker.invalidated[hist_step(&h, "end")] && !worker.invalidated[hist_step(&h, "start")])
	wl := Lineage{child = 100, definition = arr32(4), boot = arr16(5), grant = arr32(6), limit = 16, start_ms = 1000, deadline_ms = 5000}
	testing.expect(t, selection_lineage(worker, &wl))
	testing.expect_value(t, wl.base_used, u32(1))

	// An entry selection has empty carryover and still names its parent.
	entry, entry_status := hist_select(&h, "start")
	if !testing.expect_value(t, entry_status.reason, Select_Reason.None) || !testing.expect(t, entry != nil) {return}
	defer selection_release(&entry, context.allocator)
	testing.expect(t, entry.kind == .Ready && entry.form == .Empty && entry.count == 0 && entry.input_len == 0)
	testing.expect_value(t, entry.parent, u64(SELECT_PARENT))
	_, none := selection_deliveries(entry, 101, out[:])
	testing.expect(t, none)
}

@(test)
selection_refuses_unknown_missing_blob_and_dead_owner_without_effects :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}

	unknown, status := hist_select(&h, "nope")
	testing.expect(t, unknown == nil && status.reason == .Unknown_Step)
	bad_parent, bad_status := rerun_select(Select_Request{root = h.root, owner = &h.owner, token = h.token, parent = 42, step_id = "end"}, context.allocator)
	testing.expect(t, bad_parent == nil && bad_status.reason == .Store)
	wrong_token, wrong_status := rerun_select(Select_Request{root = h.root, owner = &h.owner, token = h.token + 1, parent = SELECT_PARENT, step_id = "end"}, context.allocator)
	testing.expect(t, wrong_token == nil && wrong_status.reason == .Store && wrong_status.store == .Ownership_Lost)
	empty, empty_status := hist_select(&h, "")
	testing.expect(t, empty == nil && empty_status.reason == .Invalid)

	// A removed result blob is never accepted from the journal alone.
	good, good_status := hist_select(&h, "end")
	if !testing.expect_value(t, good_status.reason, Select_Reason.None) || !testing.expect(t, good != nil) {return}
	origin := good.origins[1]
	selection_release(&good, context.allocator)
	name := result_name(origin.key, origin.ref)
	nbuf, named := name_buffer(string(name[:]))
	testing.expect(t, named && posix.unlinkat(posix.FD(h.host), cname_of(&nbuf), {}) == .OK)
	missing, missing_status := hist_select(&h, "end")
	testing.expect(t, missing == nil && missing_status.reason == .Store)
	still_missing, still_status := hist_select(&h, "start")
	testing.expect(t, still_missing == nil && still_status.reason == .Store)

	// A closed owner no longer authorizes a selection.
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	dead, dead_status := hist_select(&h, "start")
	testing.expect(t, dead == nil && dead_status.reason == .Store && dead_status.store == .Ownership_Lost)
}

@(test)
selection_names_the_failed_producer_and_regenerates_from_it :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !hist_open(t, &h, &tmpl) || !hist_run(t, &h, 1) {return}
	testing.expect_value(t, h.head.terminal.cause, rs.Cause.Failed)
	each := hist_step(&h, "each")

	// The join was never reached. Its blocking producer is the failed item,
	// not the sibling that was only fenced.
	for target in ([]string{"end", "after"}) {
		blocked, status := hist_select(&h, target)
		testing.expect(t, blocked == nil && status.reason == .Blocked)
		testing.expect_value(t, status.blocking, re.Instance{each, 1, 1})
		testing.expect_value(t, status.blocked_by, re.Reason.Latest_Failed)
	}

	// Selecting the producer needs only its own verified trigger.
	worker, worker_status := hist_select(&h, "each")
	if !testing.expect_value(t, worker_status.reason, Select_Reason.None) || !testing.expect(t, worker != nil) {return}
	defer selection_release(&worker, context.allocator)
	testing.expect(t, worker.kind == .Wave && worker.step == hist_step(&h, "start") && worker.count == 0)
}

// Rebuild the production fold of a real history for direct shadowing checks.
@(test)
selection_fold_lets_a_newer_failed_attempt_shadow_an_older_success :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	f := new(Select_Fold)
	defer free(f)
	testing.expect(t, select_fold_init(f, h.plan, h.header, false, .Ready, 0))
	_, _, status := st.committed(h.root_fd, SELECT_PARENT, nil, nil, select_fold_observe, f)
	testing.expect_value(t, status.reason, st_none())
	testing.expect(t, select_fold_finish(f))
	testing.expect_value(t, f.terminal, h.head.terminal)

	end := hist_step(&h, "end")
	first, first_status := select_resolve(f, end)
	testing.expect(t, first_status.reason == .None && first.form == .Joined && first.n_origins == 2)

	// A later failed replacement of item 0, shown only to the production fold.
	who := re.Instance{hist_step(&h, "each"), 1, 0}
	serial: u32
	for i in 1 ..= fr.MAX_BUDGET {
		if f.tickets[i].used && instance_of(&f.tickets[i]) == who {serial = u32(i)}
	}
	testing.expect(t, serial != 0)
	next := f.n_attempts
	f.attempts[next] = re.Attempt{revision = attempt_order(900, 0), instance = who, attempt = u32(next + 1), serial = serial, outcome = .Failure}
	f.tickets[serial].last = next
	f.n_attempts += 1
	_, shadowed := select_resolve(f, end)
	testing.expect_value(t, shadowed.reason, Select_Reason.Blocked)
	testing.expect_value(t, shadowed.blocking, who)
	testing.expect_value(t, shadowed.blocked_by, re.Reason.Latest_Failed)

	// The receipt projection names the same instance and nothing is carried.
	testing.expect(t, select_blocker_admitted(f, shadowed.blocking, shadowed.blocked_by))
	blocker, shown := re.disclose(re.Decision{reason = shadowed.blocked_by, blocking = shadowed.blocking}, true)
	testing.expect(t, shown)
	buf: [BLOCKED_LINE_BYTES]u8
	line, built := blocked_line(blocker, buf[:])
	testing.expect(t, built)
	testing.expect_value(t, line, "noko: workflow rerun: rerun_blocked step=1 wave=1 item=0 reason=latest_failed\n")
}
