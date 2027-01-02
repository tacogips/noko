#+build darwin
package runhost

// Confirmed local execution evidence of one boolean pause. The frozen source,
// pin, receipt, selected journal and committed replay come from the same checks
// as the root result export. Nothing here writes, repairs or launches.

import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import th "../taskhandover"
import "core:mem"

@(private)
Task_Evidence :: struct {
	binding, revision, instance, park_chain, head_chain: [32]u8,
	question:                                            [th.QUESTION_BYTES]u8,
	park_revision, head_revision:                        u64,
	resume:                                              Task_Text,
	presence, answered, pending, sole_reserved:          bool,
	answer_revision, dispatch_revision: u64,
	answer_value, live_reserved, lineage_valid: bool,
	answers, dispatches: int,
	key, dispatch_key: rs.Key,
	stopped, in_budget:                                  bool,
	cause:                                               rs.Cause,
}

@(private)
Task_Observation :: struct {
	want:                           u64,
	worker:                         u32,
	key, live_key, dispatch_key: rs.Key,
	chain: [32]u8,
	found, early_dispatch, bad_lineage: bool,
	answer_revision, dispatch_revision: u64,
	answer_value: bool,
	answers, dispatches: int,
}

@(private)
task_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	o := (^Task_Observation)(ctx)
	if o == nil || record == nil {return} // revision one is the header
	op := record.event.op
	if !o.found && op == .Dispatch && record.event.key.ticket.step == o.worker {o.early_dispatch = true}
	if revision == o.want && op == .Park {
		o.found, o.key, o.live_key, o.chain = true, record.event.key, record.event.key, digest
	}
	if !o.found {return}
	if (op == .Answer_True || op == .Answer_False) && record.event.key == o.key {
		o.answers += 1
		o.answer_revision, o.answer_value = revision, op == .Answer_True
	}
	if op == .Recover {
		for next in record.issued[:record.issued_count] {
			if next.ticket != o.key.ticket {continue}
			// Runstate rotates the attempt on recovery of an answered
			// reservation. Only its exact recorded replacement can launch.
			if o.answers != 1 || o.dispatches != 0 || next.identity != o.key.identity ||
			   next.attempt <= o.live_key.attempt || record.issued_count != 1 {
				o.bad_lineage = true
			}
			o.live_key = next
		}
	}
	if op == .Dispatch && record.event.key.ticket == o.key.ticket {
		if record.event.key != o.live_key || o.answers != 1 {o.bad_lineage = true}
		o.dispatches += 1
		o.dispatch_revision, o.dispatch_key = revision, record.event.key
	}
}

// Literal seed, serial fanout of one agent and a pass join, with the question
// on item zero.
@(private)
task_shape :: proc(plan: ^fr.Plan) -> (worker: u32, ok: bool) {
	if plan == nil || !plan.admitted || plan.n_steps != 3 || plan.agents != 1 {return 0, false}
	entry := &plan.steps[plan.entry]
	if fr.plan_node_kind(plan, plan.entry) != .Literal || entry.succ != .Fanout || entry.conc != 1 || !entry.has_q || entry.q_item != 0 {return 0, false}
	if fr.plan_node_kind(plan, entry.a) != .Agent || fr.plan_node_kind(plan, entry.b) != .Pass || plan.steps[entry.b].succ != .Finish {return 0, false}
	return entry.a, true
}

// want is the park revision. .Unsupported means a run shape, binding kind or
// declaration outside the closed local subset.
@(private)
task_evidence :: proc(root: string, id, want: u64, a: mem.Allocator, root_device: u64 = 0, root_inode: u64 = 0) -> (ev: Task_Evidence, reason: st.Reason) {
	if id == 0 || want == 0 {return {}, .Invalid}
	root_fd, device, inode, walked := walk_root(root)
	if walked != .None {return {}, walked}
	defer close_fd(root_fd)
	if root_inode != 0 && (device != root_device || inode != root_inode) {return {}, .Identity_Mismatch}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host_name := string(name[:])
	host, hr := open_named_dir(root_fd, host_name)
	if hr != .None {return {}, hr}
	defer close_fd(host)
	binding: [BINDING_BYTES]u8
	bfd, br := session_open_file(host, "binding", device, binding[:])
	if br != .None {return {}, br}
	defer close_fd(bfd)
	bytes: [RECEIPT_BYTES]u8
	rfd, er := session_open_file(host, "receipt", device, bytes[:])
	if er != .None {return {}, er}
	defer close_fd(rfd)
	if binding_is_derived(binding[:]) {return {}, .Unsupported}
	check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1}
	receipt, info, pair_reason := session_pair_verified(host, device, &check, id)
	if pair_reason != .None {return {}, pair_reason}
	defer session_check_release(&check)
	if info.version != .Plan_1 || info.kind != .Ordinary {return {}, .Unsupported}
	header := info.header

	source, serr := make([]u8, fr.MAX_INPUT_BYTES, a)
	if serr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	sn, sreason := read_private_file(host, "source", source, 0, device)
	if sreason != .None {return {}, sreason}
	if sha256(source[:sn]) != header.identity.definition {return {}, .Corrupt}
	admitted, qplan, acode := admit_or_question(source[:sn], true, a, info.version, info.header.commands)
	if len(acode) != 0 {return {}, .Unsupported}
	defer admitted_release(&admitted)
	defer question_release(&qplan)
	if qplan != nil {return {}, .Unsupported}
	pin: Maybe([32]u8)
	if check.has_pin {pin = check.pin_bytes}
	if pr := check_admitted_pin(info, pin, &admitted); pr != .None {return {}, pr}
	plan := admitted_plan(&admitted)
	worker, shaped := task_shape(plan)
	if !shaped {return {}, .Unsupported}
	declared, status := fpl.question(&admitted.handle)
	if status != .Present || declared.item != 0 {return {}, .Unsupported}
	switch {
	case declared.id == "publish" && declared.prompt == th.QUESTION_PUBLISH:
		ev.presence = false
	case declared.id == "screen" && declared.prompt == th.QUESTION_SCREEN:
		ev.presence = true
	case:
		return {}, .Unsupported
	}
	if !task_set(&ev.resume, fr.plan_step_id(plan, worker)) {return {}, .Unsupported}

	ws_a, aerr := new(rs.Workspace, a)
	if aerr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(ws_a, size_of(rs.Workspace))
		free(ws_a, a)
	}
	ws_b, berr := new(rs.Workspace, a)
	if berr != nil {return {}, .IO}
	defer {
		mem.zero_explicit(ws_b, size_of(rs.Workspace))
		free(ws_b, a)
	}
	results := Result_Ctx{host_fd = host, device = device, identity = header.identity}
	head, replayed, rstatus := st.committed_replay(root_fd, header, plan, receipt.revision, receipt.chain, result_reader, &results, ws_a, ws_b, session_read_final_check, &check)
	if rstatus.reason != .None {return {}, rstatus.reason}
	if head == nil || replayed.identity != header.identity || replayed.revision != receipt.revision || replayed.digest != receipt.chain || replayed.terminal != receipt.terminal {return {}, .Bad_Result}

	observed := Task_Observation{want = want, worker = worker}
	selected, summary, sstatus := st.committed(root_fd, id, session_read_final_check, &check, task_observe, &observed)
	if sstatus.reason != .None {return {}, sstatus.reason}
	if !session_stream_matches(selected, summary, header, receipt) {return {}, .Stale}
	if !observed.found || observed.early_dispatch {return {}, .Stale}

	ev.question = question_token(observed.key, want)
	ev.binding = sha256(binding[:])
	ev.revision = header.identity.definition
	ev.instance = admitted.instance
	ev.park_chain = observed.chain
	ev.head_chain = receipt.chain
	ev.park_revision, ev.head_revision = want, receipt.revision
	ev.answered = observed.answers == 1
	ev.answers, ev.dispatches, ev.key = observed.answers, observed.dispatches, observed.key
	ev.answer_revision, ev.answer_value = observed.answer_revision, observed.answer_value
	ev.dispatch_revision, ev.dispatch_key = observed.dispatch_revision, observed.dispatch_key
	ev.lineage_valid = !observed.bad_lineage
	ev.cause = receipt.terminal.cause
	pending, is_pending := rs.pending_question(head, plan)
	ev.pending = is_pending && pending.key == observed.key && pending.revision == want
	reserved := head.active_n == 1 && head.active[0].phase == .Reserved
	ev.sole_reserved = reserved && head.active[0].key == observed.key
	ev.live_reserved = reserved && head.active[0].key == observed.live_key
	cancelled, unsure := entry_exists(host, "cancel")
	ev.stopped = cancelled || unsure
	boot, boot_ok := native_boot(nil)
	now, now_ok := native_now(nil)
	ev.in_budget = boot_ok && now_ok && boot == info.boot && task_in_time(header, now)
	if root_inode != 0 && now < head.last_ms {ev.in_budget = false}
	return ev, .None
}

// deadline_ms is a budget counted from start_ms, not a clock time.
@(private)
task_in_time :: proc(header: rs.Header, now: u64) -> bool {
	_, in_time := fr.remaining_ms(header.start_ms, now, header.deadline_ms)
	return in_time
}
