package runstate

import fc "../flowcore"

@(private)
scheduler_cause :: proc(c: Cause) -> fc.Term {
	switch c {
	case .Timeout, .Stalled: return .Timeout
	case .Cancelled: return .Cancelled
	case .Failed: return .Failed
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Step_Limit: return .Step_Limit
	case .Succeeded: return .Succeeded
	case .Internal, .Ambiguous, .Exhausted, .None: return .Internal
	}
	return .Internal
}

@(private)
close_entry :: proc(s: ^Workspace, r: ^Record, i: int, disposition: Disposition, output := Ref{}, failure := Cause.None) {
	key := s.active[i].key
	item := Receipt{key.ticket, key.attempt, r.revision, disposition, output, failure}
	s.receipts[key.ticket.serial-1] = item
	// Closure ends the wait of this ticket, so an answer is never reused.
	if s.wait.phase != .None && s.wait.park.ticket == key.ticket {s.wait = {}}
	// Keep receipts in ticket order even when the later sibling failed first.
	pos := int(r.closed_count)
	for pos > 0 && r.closed[pos-1].ticket.serial > item.ticket.serial {
		r.closed[pos] = r.closed[pos-1]
		pos -= 1
	}
	r.closed[pos] = item
	r.closed_count += 1
	s.active_n -= 1
	for j in i..<s.active_n {s.active[j] = s.active[j+1]}
	s.active[s.active_n] = {}
}

@(private)
freeze :: proc(s: ^Workspace, r: ^Record, cause: Cause, decisive := Key{}) {
	fc.sched_stop(&s.scheduler, scheduler_cause(cause))
	end := Terminal{
		identity = s.header.identity, revision = r.revision, cause = cause,
		decisive = decisive, used = s.scheduler.used, highest_attempt = s.highest_attempt,
	}
	for s.active_n > 0 {
		if s.active[0].phase == .Dispatched {
			end.uncertain[end.uncertain_count] = s.active[0].key
			end.uncertain_count += 1
			close_entry(s, r, 0, .Uncertain)
		} else if s.active[0].phase == .Rejected {
			close_entry(s, r, 0, .Failure, {}, .Failed)
		} else {
			close_entry(s, r, 0, .Unlaunched)
		}
	}
	if cause == .Succeeded {end.sink = s.input}
	else {s.input = {}}
	s.slots = {}
	s.source_step = 0
	s.dyn = {}
	s.terminal = end
	r.terminal = end
}

@(private)
settle :: proc(s: ^Workspace, plan: ^fc.Plan, r: ^Record, index: int, data: []u8) -> bool {
	key := r.event.key
	t := key.ticket
	outcome := r.event.outcome
	text: string
	graph: fc.Dependency_Graph
	refused: fc.Items_Refusal // a success that broke a dynamic fan-out rule
	if outcome == .Success {
		kind := fc.plan_node_kind(plan, t.step)
		if fc.kind_traits(kind).recorded {
			if fc.result_valid(kind, t.wave, data) {text = string(data)}
			else if t.wave != 0 && s.scheduler.wave.dependencies {return false}
			else {outcome = .Failed}
		} else {
			#partial switch kind {
			case .Fail: outcome = .Failed
			case .Literal: text = fc.plan_literal(plan, t.step)
			case .Pass: text = input_for(s, plan, t)
			}
		}
		if outcome == .Success && s.header.dynamic_items {
			refused = dynamic_check(s, plan, t, transmute([]u8)text, &graph)
			if refused != .None {outcome = .Failed}
		}
		r.event.outcome = outcome
	}
	if outcome == .Lost {
		freeze(s, r, .Ambiguous, key)
		return true
	}
	if outcome != .Success {
		cause: Cause
		switch outcome {
		case .Failed: cause = .Failed
		case .Internal: cause = .Internal
		case .Out_Of_Memory: cause = .Out_Of_Memory
		case .Timeout: cause = .Timeout
		case .Cancelled: cause = .Cancelled
		case .Lost, .Success, .None: return false
		}
		// A failed command or data step keeps its report as evidence. It is neither
		// an input nor a sink. A refused success keeps none: data is then the result
		// itself, and the host proposes the failure again with a constant report.
		evidence: Ref
		if refused == .None && r.event.outcome == .Failed && keeps_evidence(plan, s.header, t.step) && len(data) > 0 && fc.text_valid(data) {
			evidence = result_ref(data)
			if evidence.hash == ([32]u8{}) {return false}
		}
		end: fc.Command_Failure_Evidence
		if cause == .Failed && t.wave != 0 && s.scheduler.wave.dependencies &&
		   fc.plan_node_kind(plan, t.step) == .Command {
			end = fc.command_failure_evidence(data)
			switch end {
			case .Timeout: cause = .Timeout
			case .Spawn_Failed: cause = .Internal
			case .Other, .Nonzero_Exit:
			}
		}
		if cause == .Failed && refused == .None && t.wave != 0 && s.scheduler.wave.dependencies &&
		   string(data) != fc.items_failure(.Join_Size) {
			joins := s.scheduler.joins
			retry := evidence.size != 0 && dependency_retry_allowed(s, plan, r, end)
			if !fc.sched_dependency_fail(&s.scheduler, t, retry) {return false}
			close_entry(s, r, index, .Failure, evidence, cause)
			if s.dyn.decisive == (Key{}) && fc.dependency_rows(&s.scheduler, t.wave)[t.item].status == .Failed {
				s.dyn.decisive = key
			}
			dependency_after_settlement(s, r, t, joins)
			return true
		}
		if !fc.sched_settle_fail(&s.scheduler, t, scheduler_cause(cause)) {return false}
		close_entry(s, r, index, .Failure, evidence, cause)
		freeze(s, r, cause, key)
		s.dyn.refusal = refused // after freeze, which clears the wave
		return true
	}

	bytes := transmute([]u8)text
	if len(bytes) == 0 || len(bytes) > fc.MAX_JOINED_BYTES {return false}
	ref := result_ref(bytes)
	if ref.hash == ([32]u8{}) {return false}
	joins := s.scheduler.joins
	n := s.scheduler.wave.n
	if t.wave == 0 {
		r.has_route = true
		r.route = fc.plan_route(plan, t.step, bytes)
	} else if len(bytes) > fc.MAX_TEXT_BYTES || t.item >= n {return false}
	dynamic_source := s.header.dynamic_items && t.wave == 0 && fc.plan_dynamic_source(plan, t.step)
	if dynamic_source {
		r.route.n = s.dyn.n
		row := &plan.steps[t.step]
		if row.dependencies {
			if row.mixed.present {
				for &branch, j in graph[:2] {
					target, ok := fc.mixed_target(plan,t.step,u32(j))
					if !ok {return false}
					branch.worker, branch.mapped = u8(target.step), true
				}
			}
			if !fc.sched_open_dependency(&s.scheduler, t, r.route, &graph, row.failure_policy) {return false}
		} else if !fc.sched_open_dynamic(&s.scheduler, t, r.route) {return false}
	} else if !fc.sched_settle_success(&s.scheduler, t, r.route) {return false}
	close_entry(s, r, index, .Success, ref)
	if dynamic_source {
		if s.scheduler.cause == .Step_Limit {freeze(s, r, .Step_Limit, key)}
		else {
			dynamic_open(s, t.step, bytes)
			if plan.steps[t.step].mixed.present {
				s.mixed = {source = r.closed[0], join = r.route.join}
			}
		}
	} else if t.wave != 0 && s.dyn.on {
		if !dynamic_result(s, t.item, bytes) {return false}
		if s.mixed.source.ticket.serial != 0 && !mixed_accept(s,key) {return false}
		if s.scheduler.wave.dependencies {
			dependency_after_settlement(s, r, t, joins)
		} else if s.scheduler.joins != joins {
			if !dynamic_join(s) {return false}
			s.dyn = {}
			s.source_step = 0
		}
	} else if t.wave != 0 {
		copy(s.items[t.item][:], bytes)
		s.slots[t.item] = ref
		if s.scheduler.joins != joins {
			if !join_items(s, n) {return false}
			s.slots = {}
			s.source_step = 0
		}
	} else if r.route.kind == .Fanout {
		s.source_step = t.step
		s.slots = {}
		s.input = {}
	} else {
		copy(s.text[:], bytes)
		s.input = ref
		if r.route.kind == .Sink {freeze(s, r, .Succeeded, key)}
	}
	return true
}

// Strict set: tags 0 to 14, plus tag 15 for a watch. Anything else, including a forged enum value, is
// unknown. Each mode still refuses the tags it does not admit: Reconcile and
// Loss need a version two run, Replace_Reserve a monitored run without prompt
// repair and the two prompt edges a prompt repair header.
operation_known :: proc "contextless" (op: Operation, watch := false) -> bool {
	return u8(op) <= u8(Operation.Prompt_Retry) || (watch && op == .Watch_Meta)
}

@(private)
check_command :: proc(s: ^Workspace, plan: ^fc.Plan, c: Command, replay: bool) -> (index: int, status: Status) {
	if !operation_known(c.op, s.header.watch == .Normal) || u8(c.outcome) > u8(Outcome.Lost) ||
	   (u8(c.reason) > u8(Stop_Reason.Exhausted) && (s.header.watch == .Off || c.reason != .Watch_Budget)) {return 0, .Invalid}
	// Monitored (tag 12) and version two (tags 10, 11) never mix.
	if s.pause_uncertain && (s.header.monitored || c.op == .Replace_Reserve) {return 0, .Invalid}
	if c.op == .Reconcile {return check_reconcile(s, c)}
	if c.op == .Loss {return check_loss(s, c)}
	if (c.op == .Stop) != (c.reason != .None) || (c.op == .Complete) != (c.outcome != .None) ||
	   (c.reason == .Exhausted && (!replay || s.revision != MAX_REVISION-1)) {return 0, .Invalid}
	if c.op == .Replace_Reserve && (!s.header.monitored || s.header.prompt_retry || c.outcome != .None || c.reason != .None) {
		return 0, .Invalid
	}
	if c.op == .Prompt_Reject || c.op == .Prompt_Retry {
		if !s.header.prompt_retry || c.outcome != .None || c.reason != .None || len(c.payload) != 0 {
			return 0, .Invalid
		}
		return prompt_check(s, plan, c.op, c.key)
	}
	if c.op == .Park || c.op == .Answer_True || c.op == .Answer_False {
		if len(c.payload) != 0 {return 0, .Invalid}
		i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], c.key, .Reserved)
		if !ok {return 0, .Stale}
		if c.op == .Park {
			if !wait_may_park(s, plan, c.key) {return 0, .Stale}
		} else if !wait_may_answer(s, c.key) {return 0, .Stale}
		return i, .Prepared
	}
	if c.op == .Dispatch || c.op == .Progress || c.op == .Complete || c.op == .Replace_Reserve || c.op == .Watch_Meta {
		want := Active_Phase.Reserved if c.op == .Dispatch else Active_Phase.Dispatched
		i, ok := worker_slot(s.header, &s.scheduler, s.active[:s.active_n], c.key, want)
		// A lost effect supplies no output and no progress.
		if !ok || (want == .Dispatched && s.active[i].lost) || !dependency_live(s, plan, c.key.ticket, s.active[i].reservation_revision) {return 0, .Stale}
		if c.op == .Watch_Meta && (len(c.payload) != 0 || c.key.ticket.step >= u32(plan.n_steps) ||
		   fc.plan_node_kind(plan, c.key.ticket.step) != .Agent) {
			return 0, .Invalid
		}
		if want == .Dispatched && c.key.ticket.wave != 0 && s.mixed.source.ticket.serial != 0 &&
		   !mixed_live_dispatch(s,plan,s.active[i]) {return 0, .Stale}
		if c.op == .Complete && c.outcome == .Success && !mixed_output_valid(s,plan,c.key,c.payload) {return 0, .Invalid}
		if c.op == .Replace_Reserve && c.key.ticket.wave != 0 && s.scheduler.wave.dependencies {return 0, .Invalid}
		if c.op == .Dispatch && wait_blocks_dispatch(s, plan, c.key) {return 0, .Stale}
		if c.op == .Complete && c.outcome == .Success && fc.plan_node_kind(plan, c.key.ticket.step) == .Fail {return 0, .Invalid}
		if len(c.payload) != 0 {
			kind := fc.plan_node_kind(plan, c.key.ticket.step)
			traits := fc.kind_traits(kind)
			evidence := c.outcome == .Failed && keeps_evidence(plan, s.header, c.key.ticket.step) && fc.text_valid(c.payload)
			if !evidence && (c.outcome != .Success || !traits.recorded) {return 0, .Invalid}
		}
		return i, .Prepared
	}
	if c.key != (Key{}) || len(c.payload) != 0 {return 0, .Invalid}
	return 0, .Prepared
}

// The caller must keep the current workspace and scratch disjoint and the
// plan immutable. Only a definite matching durable commit permits swapping.
prepare :: proc(
	current: ^Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, command: Command, scratch: ^Workspace,
) -> Decision {
	return propose(current, plan, expected, revision, sample, command, scratch, false)
}

@(private)
propose :: proc(
	current: ^Workspace, plan: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, command: Command, scratch: ^Workspace, replay: bool,
) -> Decision {
	if current == nil || scratch == nil || scratch == current || plan == nil || !plan.admitted ||
	   current.header.watch == .Window || current.revision == 0 || current.revision > MAX_REVISION {return {}}
	if current.header.identity != expected {return {status = .Rejected_Identity}}
	if revision != current.revision {return {status = .Rejected_Revision}}
	if current.terminal.cause != .None {return {status = .Frozen}}
	if revision >= MAX_REVISION || current.highest_attempt > 2*(revision-1) {return {}}
	i, status := check_command(current, plan, command, replay)
	if status != .Prepared {return {status = status}}
	tick := sample
	tick.cancel = tick.cancel || command.reason == .Cancel
	lost := command.reason == .Clock_Lost
	entries := current.active[:current.active_n]
	// A repeatable command is started again instead of freezing the run. Stops
	// still win: they are decided first, with recovering or not.
	repeat := command.op == .Recover && can_repeat(current, plan)
	guard := decide_priority(current.header, current.last_ms, entries, tick, lost, command.op == .Recover && !current.pause_uncertain && !repeat)
	if guard.priority == .Proceed {
		// Version two keeps an open dispatch paused. Takeover writes nothing.
		if command.op == .Recover && current.pause_uncertain && has_dispatched(entries) {return {status = .Idle}}
		// A pending question is recovered as Idle: the attempt never rotates.
		if command.op == .Poll || (command.op == .Recover && (len(entries) == 0 || current.wait.phase == .Pending)) ||
		   (command.op == .Recover && prompt_blocks_recover(current)) ||
		   (command.op == .Progress && tick.now_ms <= entries[i].last_progress_ms) {
			return {status = .Idle}
		}
	}
	r := Record{identity = expected, expected = revision, revision = revision+1, now_ms = tick.now_ms, event = command.event}
	s := scratch
	s^ = current^
	switch guard.priority {
	case .Cancelled:
		r.event = {op = .Stop, reason = .Cancel}
		freeze(s, &r, .Cancelled)
	case .Timeout:
		r.event = {op = .Poll}
		if lost {
			r.now_ms = current.last_ms
			r.event = {op = .Stop, reason = .Clock_Lost}
		}
		freeze(s, &r, .Timeout)
	case .Stalled:
		r.event = {op = .Poll}
		freeze(s, &r, .Stalled, guard.decisive)
	case .Ambiguous: freeze(s, &r, .Ambiguous)
	case .Proceed:
		switch command.op {
		case .Reserve:
			t, issued := fc.sched_issue(&s.scheduler)
			if issued {
				if !dependency_live(s, plan, t, r.revision) {return {}}
				s.highest_attempt += 1
				key := Key{expected, t, s.highest_attempt}
				s.active[s.active_n] = {key = key, reservation_revision = r.revision}
				s.active_n += 1
				r.issued[0] = key
				r.issued_count = 1
			} else if s.scheduler.cause == .Step_Limit {
				freeze(s, &r, .Step_Limit)
			} else {return {status = .Idle}}
		case .Recover:
			for entry in entries {
				if !dependency_live(s,plan,entry.key.ticket,entry.reservation_revision) {return {}}
			}
			if revision < MAX_REVISION-1 {
				wave: [fc.MAX_CONCURRENCY]Active
				copy(wave[:], entries)
				if repeat {
					for &e in wave[:len(entries)] {
						if e.phase != .Dispatched {continue}
						e.phase, e.dispatch_revision, e.last_progress_ms = .Reserved, 0, 0
					}
				}
				next, high, ok := replacement_wave(wave[:len(entries)], revision, s.highest_attempt)
				if !ok {return {}}
				s.active, s.highest_attempt = next, high
				r.issued_count = u32(s.active_n)
				for e, j in next[:s.active_n] {r.issued[j] = e.key}
			}
		case .Replace_Reserve:
				// Keep the logical ticket and its single scheduler claim. The
				// fresh attempt is strictly higher than every attempt so far
				// and stays within the header bound. A ticket with an accepted
				// receipt is never replaced.
				old := s.active[i]
				high := s.highest_attempt + 1
				if s.receipts[old.key.ticket.serial-1].disposition != .Absent {return {status = .Stale}}
				if (s.header.watch == .Off && high > u64(s.header.limit) + MAX_REPLACEMENTS) || revision >= MAX_REVISION-1 {
					return {status = .Idle}
				}
				key := Key{expected, old.key.ticket, high}
				s.highest_attempt = high
				s.active[i] = {key = key, reservation_revision = r.revision}
				r.issued[0] = key
				r.issued_count = 1
		case .Prompt_Reject: prompt_park(s, i, r.revision)
		case .Prompt_Retry:
			if !prompt_reserve(s, &r, i) {return {status = .Idle}}
		case .Dispatch:
			s.active[i].phase = .Dispatched
			s.active[i].dispatch_revision = r.revision
			s.active[i].last_progress_ms = tick.now_ms
			if command.key.ticket.wave != 0 && s.mixed.source.ticket.serial != 0 &&
			   !mixed_dispatch(s,plan,s.active[i]) {return {}}
		case .Progress: s.active[i].last_progress_ms = tick.now_ms
		case .Watch_Meta: // metadata advances the journal only
		case .Park: s.wait = Wait{phase = .Pending, park = command.key, revision = r.revision}
		case .Answer_True, .Answer_False:
			s.wait.phase = .Answered
			s.wait.answer = command.op == .Answer_True
		case .Complete:
			if !settle(s, plan, &r, i, command.payload) {return {}}
		case .Stop:
			switch command.reason {
			case .Internal: freeze(s, &r, .Internal)
			case .Out_Of_Memory: freeze(s, &r, .Out_Of_Memory)
			case .Exhausted: freeze(s, &r, .Exhausted)
			case .Watch_Budget: freeze(s, &r, .Step_Limit)
			case .None, .Cancel, .Clock_Lost: return {}
			}
		case .Reconcile: freeze(s, &r, .Failed, command.key)
		case .Loss: s.active[i].lost = true
		case .Poll: return {status = .Idle}
		}
	}
	if r.revision == MAX_REVISION && s.terminal.cause == .None {
		s^ = current^
		r = {identity = expected, expected = revision, revision = MAX_REVISION, now_ms = tick.now_ms,
		     event = {op = .Stop, reason = .Exhausted}}
		freeze(s, &r, .Exhausted)
	}
	s.revision = r.revision
	s.last_ms = max(current.last_ms, r.now_ms)
	return {status = .Prepared, record = r}
}

// Reconstruct without acquiring launch authority. A malformed record leaves
// current untouched and the candidate unusable, even on a matching prefix.
apply_record :: proc(current: ^Workspace, plan: ^fc.Plan, record: Record, payload: []u8, scratch: ^Workspace) -> bool {
	c := Command{event = record.event, payload = payload}
	d := propose(current, plan, record.identity, record.expected, {now_ms = record.now_ms}, c, scratch, true)
	if d.status == .Prepared && d.record == record {return true}
	if scratch != nil && scratch != current {scratch.revision = 0}
	return false
}
