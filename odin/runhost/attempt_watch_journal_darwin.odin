package runhost

import fr "../flowrun"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "base:runtime"

@(private)
watch_window_validate :: proc(ctx: rawptr, current: ^rs.Workspace, record: rs.Record, scratch: ^rs.Workspace) -> st.Reason {
	j := (^Window_Journal)(ctx)
	if j == nil || !j.ready || current == nil || scratch == nil || current == scratch ||
	   current.header.watch != .Window || current.header != j.s.header {return .Invalid}
	return journal_validate_pair(j, current, scratch, record)
}

@(private)
watch_recheck_binding :: proc(s: ^Session) -> bool {
	if s.watch == nil || !getpath_equals(s.root_fd, s.req.root) {return false}
	id := id_hex(s.identity.run_id)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], id[:])
	if !host_dir_ok(s.root_fd, s.host_fd, string(name[:]), s.device) {return false}
	binding: [BINDING_BYTES]u8
	n, reason := read_private_file(s.host_fd, "binding", binding[:], BINDING_BYTES, s.device)
	if reason != .None || n != len(binding) || binding != s.binding_bytes {return false}
	input: Watch_Input
	defer watch_input_clear(&input)
	if watch_read_input(s.host_fd, s.device, binding[:], &input) != .None || input != s.watch.input {return false}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {return false}
	defer {
		mem.zero_slice(source)
		delete(source, s.a)
	}
	n, reason = read_private_file(s.host_fd, "source", source, 0, s.device)
	return reason == .None && sha256(source[:n]) == s.identity.definition
}

@(private)
Watch_Checkpoint :: struct {
	revision: u64,
	digest: st.Digest,
	seen: bool,
}

@(private)
watch_checkpoint_row :: proc(ctx: rawptr, before, after, _: st.Digest, r: rs.Record) -> bool {
	point := (^Watch_Checkpoint)(ctx)
	if point.revision == r.expected {point.seen = before == point.digest}
	if point.revision == r.revision {point.seen = after == point.digest}
	return true
}

@(private)
watch_receipt_inspect :: proc(s: ^Session, revision: u64, chain: st.Digest) -> (st.Summary, st.Status) {
	point := Watch_Checkpoint{revision = revision, digest = chain}
	head, status := st.inspect_watch(&s.owner, s.token, s.header, watch_checkpoint_row, &point)
	if status.reason != .None {return {}, status}
	if revision != 0 && !point.seen && !(revision == head.revision && chain == head.digest) {
		return {}, {reason = .Stale, phase = .Validate}
	}
	if head.identity != s.identity || head.revision != s.stamp.revision || head.digest != s.stamp.digest || s.head == nil {
		return {}, {reason = .Stale, phase = .Validate}
	}
	return {identity = head.identity, revision = head.revision, digest = head.digest,
	        terminal = s.head.terminal, mode = s.binding.mode}, status
}

@(private)
watch_owner_ok :: proc(s: ^Session) -> bool {
	_, status := watch_receipt_inspect(s, 0, {})
	return status.reason == .None && watch_recheck_binding(s)
}

@(private)
watch_scheduler_prepare :: proc(s: ^Session, sample: rs.Sample, command: rs.Command) -> rs.Decision {
	if j := s.watch.window; j != nil {return window_journal_prepare(j, sample, command)}
	return rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample, command, s.scratch)
}

@(private)
Watch_Arbitration :: struct {
	s: ^Session,
	sample: rs.Sample,
	lost, stopped: bool,
	expiry: u64,
	expired: bool,
	call_context: runtime.Context,
}

@(private)
watch_before_select :: proc "contextless" (ctx: rawptr) -> bool {
	a := (^Watch_Arbitration)(ctx)
	context = a.call_context
	if !a.stopped {
		a.sample, a.lost = current_sample(a.s)
		a.stopped = stop_wins(a.s, a.sample, a.lost)
		a.expired = a.expired || (a.expiry != 0 && a.sample.now_ms >= a.expiry)
	}
	return a.stopped || a.expired
}

@(private)
watch_append :: proc(s: ^Session, sample: rs.Sample, command: rs.Command, decision: rs.Decision,
                     proposal: Watch_Proposal, recovery := false) -> Adv {
	w := s.watch
	previous := s.stamp
	selection: Watch_Selection
	when RUNHOST_DRIVER {cut_record(decision.record)}
	if decision.status != .Idle || !recovery {
		if reason := watch_prepare_delta(w.current, w.provisional, s.head, s.scratch, previous,
		                                 decision.record, proposal, &selection); reason != .None {
			return fail_store(s, reason, .Stage)
		}
	}
	hook := st.Watch_Append{evidence = selection.attachment, visit = watch_candidate_row, ctx = &selection}
	result: st.Commit_Result
	stamp: st.Stamp
	arbitration := Watch_Arbitration{s = s, call_context = context}
	if decision.record.event.op == .Replace_Reserve {arbitration.expiry = proposal.replacement_expiry}
	// A stop record already represents an arbitration outcome. Effect
	// bearing and normal completion records are checked until selection.
	if !recovery && decision.record.event.op != .Stop && decision.record.event.op != .Poll {
		hook.before_select, hook.select_ctx = watch_before_select, &arbitration
	}
	when RUNHOST_DRIVER {
		cut_point("cut_before_append", cut.op, cut.attempt, cut.revision)
	}
	if recovery {
		validate: st.Window_Validate
		if w.window != nil {validate = watch_window_validate}
		result, stamp = st.recover_watch(&s.owner, s.token, previous, s.head, s.binding, sample,
		                               decision, s.scratch, hook, validate, w.window)
	} else if j := w.window; j != nil {
		result, stamp = st.window_append_watch(&s.owner, s.token, previous, s.head, s.binding, command.event,
		                                      decision.record, watch_window_validate, j, s.scratch, hook)
	} else {
		result, stamp = st.append_watch(&s.owner, s.token, previous, s.head, s.binding, sample,
		                               command, decision.record, result_reader, &s.result_ctx, s.scratch, hook)
	}
	if result.status.reason == .Cancelled && arbitration.stopped {
		return watch_advance(s, arbitration.sample, {event = {op = .Poll}}, arbitration.lost)
	}
	if result.status.reason == .Cancelled && arbitration.expired {
		// The old worker has already joined. Keep its stop and usage paired
		// while withdrawing the replacement before the head is selected.
		p := proposal
		p.input.sample = arbitration.sample
		if p.usage != {} {p.usage.sample = arbitration.sample}
		return watch_advance(s, arbitration.sample, {event = {op = .Watch_Meta, key = command.event.key}}, false, p)
	}
	if result.status.reason != .None {
		set_store_error(s.out, result.status.reason, result.status.phase)
		if result.status.reason == .Unknown_Commit {return .Unknown}
		return .Error
	}
	if decision.status == .Idle {return .Idle}
	if !selection.visited {return fail_store(s, .Corrupt, .Acknowledge)}
	before := s.head.terminal.cause
	s.head, s.scratch, s.stamp = s.scratch, s.head, stamp
	w.current, w.provisional = w.provisional, w.current
	trace_record(s, decision.record)
	when RUNHOST_DRIVER {cut_point("cut_after_append", cut.op, cut.attempt, cut.revision)}
	when RUNHOST_DRIVER {cut_point("cut_before_receipt", cut.op, cut.attempt, cut.revision)}
	if reason := publish_receipt(s, previous); reason != .None {return fail_store(s, reason, .Acknowledge)}
	when RUNHOST_DRIVER {cut_point("cut_after_receipt", cut.op, cut.attempt, cut.revision)}
	note_terminal_commit(s, before, decision.record.event.op)
	#partial switch decision.record.event.op {
	case .Reserve: hit_barrier(s, .After_Reserve)
	case .Dispatch: hit_barrier(s, .After_Dispatch)
	case .Complete: hit_barrier(s, .After_Receipt_Commit)
	}
	return .Committed
}

@(private)
watch_advance :: proc(s: ^Session, sample: rs.Sample, command: rs.Command, lost: bool,
                      proposal: Watch_Proposal = {}) -> Adv {
	use, cmd := sample, command
	if lost {
		use, cmd = pin_clock_sample(sample, s.head.last_ms), {event = {op = .Stop, reason = .Clock_Lost}}
	}
	decision := watch_scheduler_prepare(s, use, cmd)
	if decision.status == .Idle {return .Idle}
	if decision.status == .Frozen {return .Frozen}
	if decision.status != .Prepared {return fail_store(s, .Invalid, .Validate)}
	r := decision.record
	if r.event.op == .Reserve && r.issued_count != 0 {
		_, budget := rp.watch_debit(s.watch.current.budget, .Issue, r.issued_count)
		if budget == .Root_Limit {
			cmd = {event = {op = .Stop, reason = .Watch_Budget}}
			decision = watch_scheduler_prepare(s, use, cmd)
			if decision.status != .Prepared {return fail_store(s, .Invalid, .Validate)}
			r = decision.record
		} else if budget != .Applied {return fail_store(s, .Invalid, .Validate)}
	}
	if r.event.op == .Complete && r.event.outcome == .Success && fr.plan_node_kind(s.binding.plan, r.event.key.ticket.step) == .Agent {
		ref: rs.Ref
		if j := s.watch.window; j != nil {
			evidence, ok := journal_evidence(j, r)
			if !ok {return fail_store(s, .Invalid, .Validate)}
			ref = evidence.output
		} else {
			value, needed, shaped := rs.record_payload(s.plan, s.header, r)
			if !needed || !shaped {return fail_store(s, .Invalid, .Validate)}
			ref = value
		}
		if why := stage_result(&s.result_ctx, r.event.key, ref, cmd.payload); why != .None {
			return fail_store(s, why, .Stage)
		}
		hit_barrier(s, .After_Result_Sync)
		latest, unavailable := current_sample(s)
		if stop_wins(s, latest, unavailable) {
			return watch_advance(s, latest, {event = {op = .Poll}}, unavailable)
		}
	}
	selected := proposal if r.event == cmd.event else Watch_Proposal{}
	return watch_append(s, use, cmd, decision, selected)
}

@(private)
watch_recover :: proc(s: ^Session, sample: rs.Sample, lost: bool) -> Adv {
	use := sample
	cmd := rs.Command{event = {op = .Recover}}
	if lost {
		use, cmd = pin_clock_sample(sample, s.head.last_ms), {event = {op = .Stop, reason = .Clock_Lost}}
	}
	decision := watch_scheduler_prepare(s, use, cmd)
	if decision.status != .Idle && decision.status != .Prepared {return fail_store(s, .Invalid, .Validate)}
	return watch_append(s, use, cmd, decision, {}, true)
}
