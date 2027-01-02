package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"
import sv "../sessionview"

@(private)
Watch_Lineage :: struct {
	key: rs.Key,
	epoch, sequence: u64,
	pending: u32,
	session: rc.Session_State,
	suffix_settled: bool,
	image: rs.Ref,
	assembly: st.Digest,
	engine: rc.Engine,
}

// Only live tickets occupy lineages. Images of closed tickets remain selected
// by the journal, and their accounting is accumulated once when they retire.
@(private)
Watch_Fold :: struct {
	reader: Watch_Delta_Reader,
	plan: ^fr.Plan,
	policy: rc.Policy,
	route: u32,
	budget: rp.Watch_Budget,
	retired: rc.Totals,
	attempts, receipts: u32,
	engine_revision: u64,
	observed: sv.Event_Time,
	collect: Report_Collector,
	observe: st.Observer,
	observe_ctx: rawptr,
	lines: [fr.MAX_CONCURRENCY]Watch_Lineage,
	next, paired: rc.Engine,
	image, scratch: [rc.IMAGE_MAX]u8,
}

@(private)
watch_line :: proc(f: ^Watch_Fold, ticket: fr.Ticket) -> ^Watch_Lineage {
	for &line in f.lines {
		if line.key.ticket == ticket {return &line}
	}
	return nil
}

@(private)
watch_free_line :: proc(f: ^Watch_Fold) -> ^Watch_Lineage {
	return watch_line(f, {})
}

@(private)
watch_active :: proc(head: ^rs.Workspace, key: rs.Key) -> (rs.Active, bool) {
	for entry in rs.active_view(head) {
		if entry.key == key {return entry, true}
	}
	return {}, false
}

@(private)
watch_totals_add :: proc(a: ^rc.Totals, b: rc.Totals) -> bool {
	if a.overflow || b.overflow || b.units > max(u64) - a.units {return false}
	// Every count is bounded by the selected journal revision ceiling.
	a.units += b.units
	a.launches += b.launches
	a.local_overflows += b.local_overflows
	a.provider_overflows += b.provider_overflows
	a.reported_n += b.reported_n
	a.zero_n += b.zero_n
	a.unreported_n += b.unreported_n
	a.pending_n += b.pending_n
	return true
}

@(private)
watch_image_match :: proc(f: ^Watch_Fold, e: ^rc.Engine, ref: rs.Ref) -> bool {
	n, _, ok := rc.export(e, f.image[:])
	if !ok || n != int(ref.size) || ref_of(f.image[:n]) != ref {return false}
	read, reason := watch_read_blob(f.reader.dir, f.reader.device, ref, f.scratch[:])
	return reason == .None && read == n && string(f.image[:n]) == string(f.scratch[:n])
}

@(private)
watch_replay_scalar :: proc(f: ^Watch_Fold, ref: rs.Ref, r: rs.Record) -> (rc.Watch_Replay_Input, bool) {
	if ref.size != rc.WATCH_REPLAY_BYTES {return {}, false}
	buf: [rc.WATCH_REPLAY_BYTES]u8
	n, reason := watch_read_blob(f.reader.dir, f.reader.device, ref, buf[:])
	if reason != .None {return {}, false}
	input, ok := rc.decode_watch_input(buf[:n])
	return input, ok && input.route == f.route && input.sample.now_ms == r.now_ms && !input.sample.cancel
}

@(private)
watch_decision_code :: proc(result: rc.Result) -> u32 {
	return u32(result.effect.kind) | u32(result.reason) << 8 | u32(result.status) << 16
}

@(private)
watch_outcome_matches :: proc(outcome: rs.Outcome, engine: rc.Outcome) -> bool {
	switch outcome {
	case .Success: return engine == .Success
	case .Failed: return engine == .Failed || engine == .Refused
	case .Internal, .Out_Of_Memory: return engine == .Internal
	case .Timeout: return engine == .Timeout
	case .Cancelled: return engine == .Cancelled
	case .Lost: return engine != .Success
	case .None: return false
	}
	return false
}

// Bind the engine request and the debit to the operation the scheduler
// actually selected. In particular an applied claim cannot ride on metadata.
@(private)
watch_operation :: proc(r: rs.Record, input: rc.Watch_Replay_Input, result: rc.Result, next: ^rc.Engine) -> (rp.Watch_Debit, bool) {
	req := input.request
	key := r.event.key
	if req.op != .Tick && req.key != key {return .None, false}
	if result.effect.kind != .None && result.effect.key != key {return .None, false}
	#partial switch r.event.op {
	case .Dispatch:
		return .None, req.op == .Claim && result.status == .Applied &&
		       (result.effect.kind == .Launch || result.reason == .Local_Overflow)
	case .Progress:
		return .None, req.op == .Progress && req.progress == .Output && result.status == .Applied
	case .Watch_Meta:
		#partial switch req.op {
		case .Tick:
			if result.effect.kind == .Send_Nudge {return .Nudge, true}
			return .None, result.effect.kind == .None || result.effect.kind == .Stop_Attempt
		case .Start, .Heartbeat, .Nudge_Result, .Stop_Confirmed:
			return .None, result.effect.kind == .None || result.effect.kind == .Stop_Attempt
		case: return .None, false
		}
	case .Complete:
		return .None, req.op == .Complete && result.status == .Applied && watch_outcome_matches(r.event.outcome, req.outcome)
	case .Replace_Reserve:
		if req.op != .Stop_Confirmed || result.status != .Applied || next.cause != .None {
			return .None, false
		}
		#partial switch next.next {
		case .Rerun: return .Rerun, true
		case .Handover: return .Handover, true
		case: return .None, false
		}
	case: return .None, false
	}
}

@(private)
watch_fold_issued :: proc(f: ^Watch_Fold, r: rs.Record, row: st.Watch_Delta, after: ^rs.Workspace) -> bool {
	n: u32
	for i in 0 ..< r.issued_count {
		key := r.issued[i]
		// Pure tickets still consume a scheduler debit. Every agent
		// reservation must initialize an engine at its selected prefix.
		if fr.plan_node_kind(f.plan, key.ticket.step) != .Agent {continue}
		if n >= row.count || row.changes[n].key != key {return false}
		c := row.changes[n]
		line := watch_free_line(f)
		if line == nil || watch_line(f, key.ticket) != nil ||
		   c.epoch != r.revision || c.sequence != 0 || c.engine_before != 0 ||
		   c.engine_after != rc.INIT_REVISION || c.decision != 0 || c.charge != 0 ||
		   c.input != {} || c.accounting != {} {return false}
		if rc.init(&f.next, after.header, f.policy, key, r.revision, r.now_ms) != .Ok ||
		   !watch_image_match(f, &f.next, c.after) {return false}
		line.key, line.epoch, line.image = key, c.epoch, c.after
		line.engine = f.next
		n += 1
	}
	return n == row.count
}

@(private)
watch_fold_keyed :: proc(f: ^Watch_Fold, before: ^rs.Workspace, r: rs.Record, c: st.Watch_Change) -> bool {
	line := watch_line(f, r.event.key.ticket)
	if line == nil || line.key != r.event.key || c.key != line.key || c.before != line.image ||
	   c.engine_before != line.engine.revision {return false}
	entry, active := watch_active(before, c.key)
	if !active {return false}
	epoch := entry.dispatch_revision
	if r.event.op == .Dispatch {epoch = r.revision}
	if epoch == 0 || c.epoch != epoch {return false}
	seq := line.sequence
	if r.event.op == .Progress {
		if c.sequence <= seq {return false}
		seq = c.sequence
	} else if c.sequence != 0 {return false}
	input, ok := watch_replay_scalar(f, c.input, r)
	if !ok || (input.session.state == .Live_Conversational &&
	   (input.session.bound != epoch || f.route != u32(fr.Grant_Route.Codex) + 1)) {return false}
	req := input.request
	if req.op == .Heartbeat {
		if !(line.session == .Absent && input.session.state == .Live_Conversational ||
		     line.session == .Live_Conversational && input.session.state == .Ended) {return false}
	} else if req.op != .Complete && req.op != .Stop_Confirmed && input.session.state != line.session {return false}
	if req.op == .Progress && (input.producer_first != line.sequence + 1 ||
	   input.producer_count != c.sequence - line.sequence) {return false}
	if req.id != line.engine.revision + 1 || input.retry_delay_ms != 0 {return false}
	if req.op == .Claim {
		assembly := input.assembly
		parent := line.assembly if line.engine.next == .Handover else st.Digest{}
		if input.parent_input != parent || (line.engine.next == .Handover && parent == {}) {return false}
		if assembly.hash == {} || req.final_bytes != u64(assembly.size) ||
		   req.input_rev != receipt_get_le(assembly.hash[:8]) | 1 ||
		   req.auth != watch_auth(f.route, before.revision, before.header.limit, req, c.key, req.input_rev) {return false}
	} else if req.op == .Tick && input.session.state == .Live_Conversational {
		a := mon_attempt(&line.engine, c.key)
		if a < 0 || req.auth != watch_auth(f.route, before.revision, before.header.limit,
		                                 req, c.key, line.engine.attempts[a].input_rev) {return false}
	}
	if line.pending != 0 && req.op != .Progress && req.op != .Nudge_Result && req.op != .Heartbeat {return false}
	if input.request.op == .Nudge_Result && input.request.ordinal != line.pending {return false}
	result := rc.replay_watch_input(&line.engine, &f.next, before, input)
	if !result.committed || c.decision != watch_decision_code(result) {return false}
	debit, valid := watch_operation(r, input, result, &f.next)
	if !valid || (c.charge == 1) != (debit != .None) {return false}
	budget := f.budget
	if debit == .Rerun || debit == .Handover {
		denial := rp.replacement_allowed({
			stop_confirmed = result.status == .Applied, effects_safe = input.teardown.effects == .None_Outstanding ||
			input.teardown.effects == .Reconciled, next_eligible = true, old_attempt = f.next.attempt_n,
			attempt_bound = rc.MAX_ATTEMPTS, allowance_used = f.next.allowance_used, max_replacements = f.policy.max_replacements,
			root_used = budget.issued + budget.nudges + budget.replacements, root_limit = budget.limit,
		})
		if denial != .None {return false}
	}
	if debit != .None {
		var_status: rp.Watch_Budget_Result
		budget, var_status = rp.watch_debit(budget, debit, 1)
		if var_status != .Applied {return false}
	}
	engine := &f.next
	if r.event.op == .Replace_Reserve && c.accounting == {} {return false}
	if c.accounting != {} {
		if input.request.op != .Complete && input.request.op != .Stop_Confirmed {return false}
		usage, decoded := watch_replay_scalar(f, c.accounting, r)
		if !decoded || usage.request.op != .Usage || usage.request.key != c.key ||
		   usage.session != input.session || usage.teardown != input.teardown ||
		   usage.request.id != engine.revision + 1 {return false}
		settlement := rc.replay_watch_input(engine, &f.paired, before, usage)
		if !settlement.committed || settlement.status != .Applied {return false}
		engine = &f.paired
	}
	if c.engine_after != engine.revision || !watch_image_match(f, engine, c.after) {return false}
	if req.op == .Heartbeat {line.session = input.session.state}
	if result.effect.kind == .Send_Nudge {line.pending = result.effect.ordinal}
	if input.request.op == .Nudge_Result {line.pending = 0}
	if input.request.op == .Claim {
		line.assembly = input.assembly.hash
		f.attempts += 1
	}
	f.receipts += engine.receipt_n - line.engine.receipt_n
	f.engine_revision = engine.revision
	if input.request.op == .Progress {
		f.observed = sv.fold_event_time(f.observed, {present = input.observed, ms = input.observed_ms})
		if report := report_find(&f.collect, c.key); report != nil {sr.recent_push(&report.recent, .Output)}
	}
	line.engine, line.epoch, line.sequence, line.image = engine^, epoch, seq, c.after
	f.budget = budget
	return true
}

// Called only with verified scheduler prefixes. A false return invalidates the
// entire provisional fold, including any lines changed by this callback.
@(private)
watch_fold_record :: proc(ctx: rawptr, before, after: ^rs.Workspace, predecessor, successor, attachment: st.Digest, r: rs.Record) -> bool {
	f := (^Watch_Fold)(ctx)
	if f == nil || f.plan == nil || r.issued_count > len(r.issued) || r.closed_count > len(r.closed) ||
	   before.scheduler.used != f.budget.issued ||
	   !watch_read_selected_delta(&f.reader, predecessor, successor, attachment, r) {return false}
	row := &f.reader.last
	issued := after.scheduler.used
	if issued < f.budget.issued {return false}
	if issued > f.budget.issued {
		if r.event.op != .Reserve || issued - f.budget.issued != r.issued_count {return false}
		budget, status := rp.watch_debit(f.budget, .Issue, issued - f.budget.issued)
		if status != .Applied {return false}
		f.budget = budget
	}
	#partial switch r.event.op {
	case .Reserve:
		if !watch_fold_issued(f, r, row^, after) {return false}
	case .Dispatch, .Progress, .Complete, .Replace_Reserve, .Watch_Meta:
		if line := watch_line(f, r.event.key.ticket); line != nil {
			if row.count == 0 {
				// A terminal ambiguity is always safe. A definite no-start
				// or a confirmed stop can also close without new engine input.
				if r.event.op != .Complete || line.engine.attempt_n == 0 {return false}
				last := line.engine.attempts[line.engine.attempt_n - 1]
				if last.key != line.key {return false}
				if !(r.event.outcome == .Lost ||
				     r.event.outcome == .Failed && last.result == .Local_Overflow ||
				     r.event.outcome == .Internal && last.phase == .Claimed ||
				     r.event.outcome == .Timeout && last.phase == .Fenced) {return false}
			} else if row.count != 1 || !watch_fold_keyed(f, before, r, row.changes[0]) {return false}
		} else if row.count != 0 || fr.plan_node_kind(f.plan, r.event.key.ticket.step) == .Agent || r.event.op == .Watch_Meta ||
		          r.event.op == .Progress || r.event.op == .Replace_Reserve {return false}
	case .Poll, .Stop, .Recover:
		if row.count != 0 {return false}
	case: return false
	}
	record := r
	report_observe(&f.collect, r.revision, successor, &record)
	if f.observe != nil {f.observe(f.observe_ctx, r.revision, successor, &record)}
	if f.collect.overflow {return false}
	for i in 0 ..< r.issued_count {
		key := r.issued[i]
		if r.event.op == .Recover || r.event.op == .Replace_Reserve {
			if line := watch_line(f, key.ticket); line != nil {
				old, existed := watch_active(before, line.key)
				fresh, reserved := watch_active(after, key)
				if !existed || !reserved || fresh.phase != .Reserved || key.attempt <= line.key.attempt ||
				   line.pending != 0 || line.engine.cause != .None {return false}
				if r.event.op == .Recover && old.phase != .Reserved {return false}
				if line.engine.attempt_n != 0 {
					last := line.engine.attempts[line.engine.attempt_n - 1]
					if last.phase != .Fenced || last.usage == .Pending ||
					   (line.engine.next != .Handover && line.engine.next != .Rerun) {return false}
				}
				line.key, line.epoch, line.sequence = key, r.revision, 0
				line.session = .Absent
			}
		}
	}
	for i in 0 ..< r.closed_count {
		receipt := r.closed[i]
		if line := watch_line(f, receipt.ticket); line != nil {
			if receipt.attempt != line.key.attempt {return false}
			// Retain only outstanding keys for frozen accounting. Their
			// totals are projected with the active lines to avoid duplicates.
			if receipt.disposition != .Uncertain {
				if !watch_totals_add(&f.retired, rc.inspect(&line.engine).totals) {return false}
				line^ = {}
			}
		}
	}
	return true
}

@(private)
watch_fold_totals :: proc(f: ^Watch_Fold) -> rc.Totals {
	total := f.retired
	for &line in f.lines {
		if !watch_totals_add(&total, rc.inspect(&line.engine).totals) {total.overflow = true; break}
	}
	return total
}
