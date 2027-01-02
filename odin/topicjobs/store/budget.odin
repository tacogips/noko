package topicjobs_store

import "core:encoding/json"
import "core:mem"
import jobs ".."

@(private)
REPRESENTATIVE_RECEIPT :: "evt-0123456789abcdef0123456789abcdef"
@(private)
MAX_IMAGE_IDS :: jobs.MAX_OCCURRENCES + jobs.MAX_RECORDS + jobs.MAX_FEEDBACK + 2 * jobs.MAX_SUGGESTIONS

// Count protected remaining transitions across all subjects:
// 2 per marked Claimed occurrence (offer_started) + 1 per Dispatched occurrence.
@(private)
protected_pending :: proc(image: ^jobs.Image) -> int {
	if image == nil || image.occurrence_count < 0 || image.occurrence_count > jobs.MAX_OCCURRENCES {
		return 0
	}
	n := 0
	for &item in image.occurrences[:image.occurrence_count] {
		#partial switch item.stage {
		case .Claimed:
			if item.offer_started {n += 2}
		case .Dispatched:
			n += 1
		}
	}
	return n
}

@(private)
decimal_digits :: proc(v: u64) -> int {
	if v < 10 {return 1}
	if v < 100 {return 2}
	if v < 1000 {return 3}
	if v < 10000 {return 4}
	return 5
}

@(private)
header_growth :: proc(last_id: u64, n: int) -> int {
	if n <= 0 {return 0}
	cap := u64(MAX_IMAGE_IDS)
	target := cap
	if last_id < cap {
		rem := cap - last_id
		if u64(n) < rem {
			target = last_id + u64(n)
		}
	}
	growth := decimal_digits(target) - decimal_digits(last_id)
	return growth if growth > 0 else 0
}

@(private)
marshaled_len :: proc(value: any, allocator: mem.Allocator) -> (int, jobs.Failure) {
	line, err := json.marshal(value, allocator = allocator)
	if err != nil {return 0, .IO}
	return len(line), .None
}

@(private)
entry_line_len :: proc(entry: jobs.Entry, allocator: mem.Allocator) -> (int, jobs.Failure) {
	n, failure := marshaled_len(entry, allocator)
	if failure != .None {return 0, failure}
	return n + 1, .None
}

@(private)
scalar_delta :: proc(old_val, new_val: any, allocator: mem.Allocator) -> (int, jobs.Failure) {
	old_len, f1 := marshaled_len(old_val, allocator)
	if f1 != .None {return 0, f1}
	new_len, f2 := marshaled_len(new_val, allocator)
	if f2 != .None {return 0, f2}
	return new_len - old_len, .None
}

@(private)
dispatched_reserve :: proc(
	subject: jobs.Subject,
	occ_id, attempt: u64,
	receipt: string,
	run_number: u64,
	cur_stage: jobs.Stage,
	cur_outcome: jobs.Outcome,
	allocator: mem.Allocator,
) -> (int, jobs.Failure) {
	stage_delta, f1 := scalar_delta(cur_stage, jobs.Stage.Finished, allocator)
	if f1 != .None {return 0, f1}
	best := 0
	for outcome in ([]jobs.Outcome{.Succeeded, .Cancelled, .Failed, .Refused}) {
		entry := jobs.Entry{
			sequence      = u64(MAX_IMAGE_IDS),
			occurrence    = occ_id,
			subject       = subject,
			stage         = .Finished,
			outcome       = outcome,
			attempt       = attempt,
			event_receipt = receipt,
			run_number    = run_number,
		}
		line_len, f2 := entry_line_len(entry, allocator)
		if f2 != .None {return 0, f2}
		out_delta, f3 := scalar_delta(cur_outcome, outcome, allocator)
		if f3 != .None {return 0, f3}
		total := line_len + stage_delta + out_delta
		if total > best {best = total}
	}
	return best, .None
}

@(private)
marked_claim_reserve :: proc(occ: ^jobs.Occurrence, allocator: mem.Allocator) -> (int, jobs.Failure) {
	best := 0

	// Branch 1: closing Mark (offer_started true -> false).
	close_delta, f0 := scalar_delta(true, false, allocator)
	if f0 != .None {return 0, f0}
	if close_delta > best {best = close_delta}

	// Branch 2: definitive pre-publication refusal (Skipped/Refused).
	refuse_entry := jobs.Entry{
		sequence      = u64(MAX_IMAGE_IDS),
		occurrence    = occ.id,
		subject       = occ.subject,
		stage         = .Skipped,
		outcome       = .Refused,
		attempt       = occ.attempt,
		event_receipt = occ.event_receipt,
		run_number    = occ.run_number,
	}
	refuse_line, f1 := entry_line_len(refuse_entry, allocator)
	if f1 != .None {return 0, f1}
	skip_stage_delta, f2 := scalar_delta(occ.stage, jobs.Stage.Skipped, allocator)
	if f2 != .None {return 0, f2}
	refuse_out_delta, f3 := scalar_delta(occ.outcome, jobs.Outcome.Refused, allocator)
	if f3 != .None {return 0, f3}
	refuse_total := refuse_line + skip_stage_delta + refuse_out_delta
	if refuse_total > best {best = refuse_total}

	// Branch 3: Dispatch (with representative receipt & max u64 run) + Finish.
	rep_receipt := REPRESENTATIVE_RECEIPT
	rep_run := max(u64)
	disp_entry := jobs.Entry{
		sequence      = u64(MAX_IMAGE_IDS),
		occurrence    = occ.id,
		subject       = occ.subject,
		stage         = .Dispatched,
		outcome       = .None,
		attempt       = occ.attempt,
		event_receipt = rep_receipt,
		run_number    = rep_run,
	}
	disp_line, f4 := entry_line_len(disp_entry, allocator)
	if f4 != .None {return 0, f4}
	disp_stage_delta, f5 := scalar_delta(occ.stage, jobs.Stage.Dispatched, allocator)
	if f5 != .None {return 0, f5}
	receipt_delta, f6 := scalar_delta(occ.event_receipt, rep_receipt, allocator)
	if f6 != .None {return 0, f6}
	run_delta, f7 := scalar_delta(occ.run_number, rep_run, allocator)
	if f7 != .None {return 0, f7}
	disp_cost := disp_line + disp_stage_delta + receipt_delta + run_delta
	if disp_cost > best {best = disp_cost}

	finish_res, f8 := dispatched_reserve(
		occ.subject, occ.id, occ.attempt, rep_receipt, rep_run, .Dispatched, .None, allocator,
	)
	if f8 != .None {return 0, f8}
	combined := disp_cost + finish_res
	if combined > best {best = combined}

	return best, .None
}

@(private)
image_budget_reserve :: proc(image: ^jobs.Image, allocator: mem.Allocator) -> (reserve: int, pending: int, failure: jobs.Failure) {
	pending = protected_pending(image)
	if pending == 0 {return 0, 0, .None}
	sum := 0
	for &item in image.occurrences[:image.occurrence_count] {
		item_res := 0
		#partial switch item.stage {
		case .Claimed:
			if !item.offer_started {continue}
			item_res, failure = marked_claim_reserve(&item, allocator)
		case .Dispatched:
			item_res, failure = dispatched_reserve(
				item.subject, item.id, item.attempt, item.event_receipt, item.run_number,
				item.stage, item.outcome, allocator,
			)
		case:
			continue
		}
		if failure != .None {return 0, pending, failure}
		if item_res > MAX_IMAGE - sum {return MAX_IMAGE, pending, .None}
		sum += item_res
	}
	hdr := header_growth(image.last_id, pending)
	if hdr > MAX_IMAGE - sum {return MAX_IMAGE, pending, .None}
	return sum + hdr, pending, .None
}

// Verify that an encoded prospective image fits MAX_IMAGE together with the
// conservative byte reserve for all marked Claimed and Dispatched occurrences
// across subjects. For a legacy image already in deficit, allow only commits
// that strictly reduce the protected pending count.
@(private)
image_budget_ok :: proc(encoded_len: int, image: ^jobs.Image, before_pending: int, allocator: mem.Allocator) -> jobs.Failure {
	if encoded_len < 0 || encoded_len > MAX_IMAGE {return .Exhausted}
	reserve, pending, failure := image_budget_reserve(image, allocator)
	if failure != .None {return failure}
	if pending == 0 {return .None}
	if reserve <= MAX_IMAGE - encoded_len {return .None}
	if pending < before_pending {return .None}
	return .Exhausted
}
