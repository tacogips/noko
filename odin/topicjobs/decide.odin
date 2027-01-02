package topicjobs

import "../routine"

@(private)
MUTANT :: #config(TOPIC_JOBS_MUTANT, "")

binding :: proc(image: ^Image, subject: Subject) -> ^Binding {
	for &row in image.bindings[:image.binding_count] {
		if row.subject == subject {return &row}
	}
	return nil
}

occurrence :: proc(image: ^Image, subject: Subject, id: u64) -> ^Occurrence {
	for &row in image.occurrences[:image.occurrence_count] {
		if row.id == id && row.subject == subject {return &row}
	}
	return nil
}

authorized :: proc(row: ^Binding, live: Authority) -> bool {
	return row != nil && live.active && row.subject == live.subject
}

current :: proc(row: ^Binding, live: Authority) -> bool {
	if !authorized(row, live) || row.revoked || row.policy != live.policy {return false}
	when MUTANT == "generation" {return true}
	return row.generation == live.generation
}

pins_current :: proc(row: ^Binding, live: Authority, pins: Pins) -> bool {
	return current(row, live) && pins.policy == live.policy &&
	       pins.generation == row.generation && pins.schedule == row.record.revision &&
	       pins.link == row.record.link
}

@(private)
room :: proc(image: ^Image, ids: u64, entries := 0) -> bool {
	return ids <= max(u64) - image.last_id && entries <= MAX_RECORDS - image.entry_count
}

// Unresolved occurrences reserve their remaining journal rows across all
// subjects. A claim or dispatch spends one of those rows and releases one.
@(private)
has_capacity :: proc(image: ^Image, cost: int) -> bool {
	if image.entry_count < 0 || image.entry_count > MAX_RECORDS ||
	   image.occurrence_count < 0 || image.occurrence_count > MAX_OCCURRENCES {return false}
	remaining := MAX_RECORDS - image.entry_count
	debt := 0
	for &item in image.occurrences[:image.occurrence_count] {
		#partial switch item.stage {
		case .Queued: debt += 3
		case .Claimed: debt += 2
		case .Dispatched: debt += 1
		}
	}
	return debt <= remaining && cost <= remaining - debt
}

@(private)
issue :: proc(image: ^Image) -> u64 {
	image.last_id += 1
	return image.last_id
}

@(private)
record_stage :: proc(image: ^Image, row: ^Occurrence, stage: Stage, outcome: Outcome) {
	row.stage, row.outcome = stage, outcome
	image.entries[image.entry_count] = Entry{
		sequence = issue(image), occurrence = row.id, subject = row.subject,
		stage = stage, outcome = outcome, attempt = row.attempt,
		event_receipt = row.event_receipt, run_number = row.run_number,
	}
	image.entry_count += 1
}

// Record the automatic decision before an offer. Both entries are recorded
// for a due occurrence even if it immediately becomes queued or skipped.
admit :: proc(image: ^Image, live: Authority, item: Occurrence, skip := Outcome.None) -> Result {
	row := binding(image, live.subject)
	if !current(row, live) {return {.Denied, 0, false}}
	is_manual := item.manual.action == .Run
	if item.subject != live.subject || item.id != 0 || item.stage != .Invalid ||
	   item.outcome != .None || item.attempt != 0 || item.event_receipt != "" ||
	   item.run_number != 0 || item.second < 0 || item.fired_at < item.second ||
	   (is_manual && (item.manual.id == 0 || skip != .None)) ||
	   (!is_manual && item.manual != {}) {return {.Usage, 0, false}}
	queued := 0
	for prior in image.occurrences[:image.occurrence_count] {
		if prior.subject != live.subject {continue}
		if is_manual && prior.manual.id == item.manual.id {
			if prior.manual != item.manual || prior.pins.policy != live.policy ||
			   prior.pins.generation != live.generation {return {.Conflict, 0, false}}
			return {.None, prior.id, false}
		}
		if is_manual && prior.manual.action == .Run && prior.stage == .Queued {queued += 1}
		if !is_manual && prior.manual == {} && prior.second == item.second {
			return {.None, prior.id, false}
		}
	}
	if !pins_current(row, live, item.pins) ||
	   (is_manual && item.manual.base != row.record.revision) ||
	   (!is_manual && item.second <= row.watermark) {return {.Conflict, 0, false}}
	if queued >= MANUAL_CAP {return {.Busy, 0, false}}
	if image.occurrence_count == MAX_OCCURRENCES || !room(image, 3, 2) {
		return {.Exhausted, 0, false}
	}
	if !has_capacity(image, 5 if skip == .None else 2) {return {.Exhausted, 0, false}}
	new := &image.occurrences[image.occurrence_count]
	new^ = item
	new.id = issue(image)
	image.occurrence_count += 1
	record_stage(image, new, .Due, .None)
	record_stage(image, new, .Queued if skip == .None else .Skipped, skip)
	if !is_manual {row.watermark = item.second}
	return {.None, new.id, true}
}

claim :: proc(image: ^Image, live: Authority, id: u64) -> Result {
	row := binding(image, live.subject)
	item := occurrence(image, live.subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Queued {return {.Conflict, 0, false}}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	if !pins_current(row, live, item.pins) {
		record_stage(image, item, .Skipped, .Stale)
		return {.None, id, true}
	}
	for prior in image.occurrences[:image.occurrence_count] {
		if prior.subject == live.subject && (prior.stage == .Claimed || prior.stage == .Dispatched) {
			return {.Busy, 0, false}
		}
	}
	if !has_capacity(image, 0) {return {.Exhausted, 0, false}}
	item.attempt = image.last_id + 1
	record_stage(image, item, .Claimed, .None)
	return {.None, item.attempt, true}
}

// Evidence adapters must first match the exact publication and attempt.
// A zero run number is permitted only for a confirmed launch refusal.
dispatched :: proc(image: ^Image, subject: Subject, id, attempt: u64, receipt: string, run: u64) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Claimed || attempt == 0 || item.attempt != attempt || receipt == "" {
		return {.Conflict, 0, false}
	}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	item.event_receipt, item.run_number = receipt, run
	record_stage(image, item, .Dispatched, .None)
	return {.None, id, true}
}

finish :: proc(image: ^Image, subject: Subject, id, attempt: u64, receipt: string, run: u64, outcome: Outcome) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Dispatched || item.attempt != attempt || item.event_receipt != receipt ||
	   item.run_number != run || (run == 0 && outcome != .Refused) ||
	   (outcome != .Succeeded && outcome != .Failed && outcome != .Cancelled && outcome != .Refused) {
		return {.Conflict, 0, false}
	}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	record_stage(image, item, .Finished, outcome)
	return {.None, id, true}
}

binding_add :: proc(image: ^Image, live: Authority, record: routine.Record, grant: [32]u8, consent := Request{}) -> Result {
	if !live.active || live.generation != 0 || live.policy == 0 {return {.Denied, 0, false}}
	if binding(image, live.subject) != nil {return {.Conflict, 0, false}}
	if image.binding_count == MAX_BINDINGS {return {.Exhausted, 0, false}}
	if !routine.record_valid(record) || record.revision != 1 || record.policy != .Queue ||
	   record.cap != 1 || record.status != .Active || record.deleted {return {.Usage, 0, false}}
	for prior in image.bindings[:image.binding_count] {
		if prior.record.id == record.id {return {.Conflict, 0, false}}
	}
	image.bindings[image.binding_count] = Binding{
		subject = live.subject, policy = live.policy, generation = 1,
		record = record, grant = grant, watermark = record.anchor_ms / 1000,
		provision = {consent, live.policy, grant},
	}
	image.binding_count += 1
	return {.None, 1, true}
}

grant_update :: proc(image: ^Image, live: Authority, cmd: Request) -> Result {
	row := binding(image, live.subject)
	if row == nil {return {.Missing, 0, false}}
	if cmd.action != .Revoke && cmd.action != .Rebind {return {.Usage, 0, false}}
	if cmd.action == .Rebind && !live.active {return {.Denied, 0, false}}
	if row.change != {} && row.change.prior == live.generation && row.change.policy == live.policy &&
	   row.change.request == cmd {return {.None, row.generation, false}}
	if live.generation != row.generation || cmd.base != row.record.revision {
		return {.Conflict, 0, false}
	}
	if row.generation == max(u64) {return {.Exhausted, 0, false}}
	queued := 0
	for item in image.occurrences[:image.occurrence_count] {
		if item.subject == row.subject && item.stage == .Queued {queued += 1}
	}
	if !room(image, u64(queued), queued) {return {.Exhausted, 0, false}}
	for &item in image.occurrences[:image.occurrence_count] {
		if item.subject == row.subject && item.stage == .Queued {
			record_stage(image, &item, .Skipped, .Stale)
		}
	}
	row.change = {cmd, live.policy, row.generation}
	row.generation += 1
	row.revoked = cmd.action == .Revoke
	if !row.revoked {row.policy = live.policy}
	return {.None, row.generation, true}
}

feedback_record :: proc(image: ^Image, live: Authority, cmd: Request) -> Result {
	row := binding(image, live.subject)
	if !current(row, live) {return {.Denied, 0, false}}
	if cmd.action != .Feedback || cmd.id == 0 ||
	   (cmd.rating != .Helpful && cmd.rating != .Too_Frequent) {return {.Usage, 0, false}}
	item := occurrence(image, live.subject, cmd.target)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Finished || item.outcome != .Succeeded {return {.Conflict, 0, false}}
	for old in image.feedback[:image.feedback_count] {
		if old.subject != live.subject {continue}
		if old.command.target == cmd.target || old.command.id == cmd.id {
			if old.command != cmd || old.policy != live.policy || old.generation != live.generation {
				return {.Conflict, 0, false}
			}
			return {.None, old.id, false}
		}
	}
	if row.record.revision != cmd.base {return {.Conflict, 0, false}}
	propose := cmd.rating == .Too_Frequent && row.record.policy == .Queue
	if image.feedback_count == MAX_FEEDBACK || (propose && image.suggestion_count == MAX_SUGGESTIONS) ||
	   !room(image, 2 if propose else 1) {return {.Exhausted, 0, false}}
	fact := Feedback{
		id = issue(image), subject = live.subject, command = cmd,
		policy = live.policy, generation = live.generation,
	}
	if propose {
		s := Suggestion{
			id = issue(image), feedback = fact.id, occurrence = item.id, subject = live.subject,
			base = cmd.base, policy = live.policy, generation = live.generation,
			workflow = row.record.workflow, link = row.record.link,
			before = row.record.policy, before_cap = row.record.cap,
		}
		s.digest = preview_digest(s)
		image.suggestions[image.suggestion_count] = s
		image.suggestion_count += 1
		fact.suggestion = s.id
	}
	image.feedback[image.feedback_count] = fact
	image.feedback_count += 1
	return {.None, fact.id, true}
}

resolve :: proc(image: ^Image, live: Authority, cmd: Request, now_ms: i64) -> Result {
	row := binding(image, live.subject)
	if !current(row, live) {return {.Denied, 0, false}}
	if cmd.id == 0 || (cmd.action != .Accept && cmd.action != .Dismiss) {return {.Usage, 0, false}}
	for &s in image.suggestions[:image.suggestion_count] {
		if s.subject != live.subject || s.id != cmd.target {continue}
		decided := s.choice != .Pending
		when MUTANT == "second-decision" {decided = false}
		if decided {
			if s.decision != cmd || s.policy != live.policy || s.generation != live.generation {
				return {.Conflict, 0, false}
			}
			return {.None, s.receipt, false}
		}
		if s.digest != cmd.digest || s.policy != live.policy || s.generation != live.generation ||
		   s.base != cmd.base || s.base != row.record.revision || s.workflow != row.record.workflow ||
		   s.link != row.record.link || s.before != row.record.policy || s.before_cap != row.record.cap {
			return {.Conflict, 0, false}
		}
		for other in image.suggestions[:image.suggestion_count] {
			if other.id != s.id && other.subject == live.subject && other.decision.id == cmd.id {
				return {.Conflict, 0, false}
			}
		}
		if !room(image, 1) {return {.Exhausted, 0, false}}
		if cmd.action == .Accept {
			next, err := routine.decide(row.record, true, {
				action = .Set_Overlap, target = row.record.id, expected = s.base, policy = .Skip,
			}, row.record.owner, "", now_ms, nil)
			if err != .None {return {.Conflict, 0, false}}
			row.record = next
		}
		s.choice = .Accepted if cmd.action == .Accept else .Dismissed
		s.decision, s.receipt = cmd, issue(image)
		return {.None, s.receipt, true}
	}
	return {.Missing, 0, false}
}

// Fence pending work on a policy, grant or schedule change. A claimed or
// dispatched item remains reserved for receipt reconciliation.
fence :: proc(image: ^Image, row: ^Binding, live: Authority) -> Result {
	count := 0
	for item in image.occurrences[:image.occurrence_count] {
		if item.subject == row.subject && item.stage == .Queued && !pins_current(row, live, item.pins) {
			count += 1
		}
	}
	if !room(image, u64(count), count) {return {.Exhausted, 0, false}}
	for &item in image.occurrences[:image.occurrence_count] {
		if item.subject == row.subject && item.stage == .Queued && !pins_current(row, live, item.pins) {
			record_stage(image, &item, .Skipped, .Stale)
		}
	}
	return {.None, 0, count != 0}
}

// Record which attempts might have entered the event writer. Clearing the
// fence is only permitted after a known non-publication outcome.
offer_mark :: proc(image: ^Image, subject: Subject, id, attempt: u64, opening: bool) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Claimed || item.attempt != attempt || item.offer_started == opening {
		return {.Conflict, 0, false}
	}
	if opening && !has_capacity(image, 0) {return {.Exhausted, 0, false}}
	item.offer_started = opening
	return {.None, id, true}
}

// A reserved attempt that provably never reached the receipt writer may be
// fenced permanently when its input or live authority can no longer be used.
fence_unoffered :: proc(image: ^Image, subject: Subject, id, attempt: u64) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Claimed || item.attempt != attempt || item.offer_started {return {.Conflict, 0, false}}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	record_stage(image, item, .Skipped, .Stale)
	return {.None, id, true}
}

fence_queued :: proc(image: ^Image, subject: Subject, id: u64) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Queued {return {.Conflict, 0, false}}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	record_stage(image, item, .Skipped, .Stale)
	return {.None, id, true}
}

// The caller has a definitive pre-publication refusal from the event writer.
refuse_offer :: proc(image: ^Image, subject: Subject, id, attempt: u64) -> Result {
	item := occurrence(image, subject, id)
	if item == nil {return {.Missing, 0, false}}
	if item.stage != .Claimed || item.attempt != attempt || !item.offer_started {return {.Conflict, 0, false}}
	if !room(image, 1, 1) {return {.Exhausted, 0, false}}
	record_stage(image, item, .Skipped, .Refused)
	return {.None, id, true}
}
