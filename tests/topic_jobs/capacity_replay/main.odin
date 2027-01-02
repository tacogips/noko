// Replay only the capacity model. The old topic-job consumer and its ITFs
// use a separate schema.
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"

import jobs "../../../odin/topicjobs"
import store "../../../odin/topicjobs/store"
import tp "../../../odin/topics"
import wb "../../../odin/workboard"
import q "../../../vendor/raven/quint-odin"

PREFIX_JOBS :: 1636
BASE_ENTRIES :: PREFIX_JOBS * 5
BASE_ID :: PREFIX_JOBS * 6
WINDOW :: 12
MAX_TRACKED :: WINDOW / 2
TRACE_RECEIPT :: "capacity-trace"
BOT :: tp.MainBot_ID(3)
HEADER :: store.Header{version = store.VERSION, owner = {1, 2}, directory = {1, 4}, lock = {1, 5}}

Op :: enum {
	Init, Init_Legacy, Admit_Queued, Admit_Skip, Admit_Overlap, Claim,
	Offer_Open, Offer_Close, Dispatch, Dispatch_Refused, Finish, Pause, Resume,
	Fence, Rebind, Revoke, Fence_Queued, Fence_Unoffered, Refuse_Offer,
}
OP_NAMES := [Op]string{
	.Init = "init", .Init_Legacy = "init_legacy", .Admit_Queued = "admit_queued",
	.Admit_Skip = "admit_skip", .Admit_Overlap = "admit_overlap", .Claim = "claim",
	.Offer_Open = "offer_open", .Offer_Close = "offer_close", .Dispatch = "dispatch",
	.Dispatch_Refused = "dispatch_refused", .Finish = "finish", .Pause = "pause",
	.Resume = "resume", .Fence = "fence", .Rebind = "rebind", .Revoke = "revoke",
	.Fence_Queued = "fence_queued", .Fence_Unoffered = "fence_unoffered", .Refuse_Offer = "refuse_offer",
}
STAGES := [jobs.Stage]string{
	.Invalid = "Invalid", .Due = "Due", .Queued = "Queued", .Skipped = "Skipped",
	.Claimed = "Claimed", .Dispatched = "Dispatched", .Finished = "Finished",
}
OUTCOMES := [jobs.Outcome]string{
	.None = "None", .Succeeded = "Succeeded", .Failed = "Failed", .Cancelled = "Cancelled",
	.Collapsed = "Collapsed", .Overlap = "Overlap", .Stale = "Stale", .Refused = "Refused",
}
FAILURES := [jobs.Failure]string{
	.Internal = "Internal", .None = "None", .Usage = "Usage", .Denied = "Denied",
	.Missing = "Missing", .Conflict = "Conflict", .Busy = "Busy", .Unsafe = "Unsafe",
	.Corrupt = "Corrupt", .Exhausted = "Exhausted", .IO = "IO", .Unknown = "Unknown",
}

Input :: struct {
	op: Op,
	subject, key: int,
	grant: u64,
}

Binding :: struct {
	active, revoked: bool,
	policy, bound, generation, change_key, change_policy, change_prior: u64,
	watermark: i64,
	change_op: string,
}

Item :: struct {
	subject: int,
	id, request, policy, generation, attempt, run_number: u64,
	second: i64,
	stage, outcome, receipt: string,
	offered: bool,
}

Image :: struct {
	entries, item_count: int,
	last_id: u64,
	bindings: [2]Binding,
	items: [MAX_TRACKED]Item,
}

Output :: struct {
	failure: string,
	result_id: u64,
	changed, stable, covered_before: bool,
	debt: int,
}

Expected :: struct {
	image: Image,
	output: Output,
}

Storage :: struct {
	receipts: [PREFIX_JOBS][32]u8,
	legacy: virtual.Arena,
	legacy_ready: bool,
}

Run :: struct {
	image: ^jobs.Image,
	topics: ^tp.State,
	storage: ^Storage,
	subjects: [2]jobs.Subject,
	got: Expected,
}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, key: string, $T: typeid) -> (T, q.Decode_Error) {
	return q.expect_int(q.field_value(r, key), T)
}

str_field :: proc(r: q.Record, key: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, key))
}

flag :: proc(r: q.Record, key: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, key))
}

decode_action :: proc(row: q.Record, _: mem.Allocator) -> (a: Input, why: q.Decode_Error) {
	q.require_exact_fields(row, {"input", "image", "output"}) or_return
	r := q.expect_record(q.field_value(row, "input")) or_return
	q.require_exact_fields(r, {"op", "subject", "key", "grant"}) or_return
	op := str_field(r, "op") or_return
	a.subject = number(r, "subject", int) or_return
	a.key = number(r, "key", int) or_return
	a.grant = number(r, "grant", u64) or_return
	if a.subject < 0 || a.subject >= 2 || a.grant > 3 {return {}, bad("invalid subject or grant")}
	for name, value in OP_NAMES {
		if op != name {continue}
		a.op = value
		switch a.op {
		case .Init, .Init_Legacy:
			if a.subject != 0 || a.key != 0 || a.grant != 0 {return {}, bad("invalid init")}
		case .Admit_Queued:
			if a.key < -2 || a.key == 0 || a.key > 3 {return {}, bad("invalid queue identity")}
		case .Admit_Skip, .Admit_Overlap, .Rebind, .Revoke:
			if a.key < 1 || a.key > 3 {return {}, bad("invalid request or second")}
		case .Pause, .Resume, .Fence:
			if a.key != 0 {return {}, bad("unexpected key")}
		case .Claim, .Offer_Open, .Offer_Close, .Dispatch, .Dispatch_Refused, .Finish,
		     .Fence_Queued, .Fence_Unoffered, .Refuse_Offer:
			if a.key < 0 || a.key >= MAX_TRACKED {return {}, bad("invalid occurrence index")}
		}
		return a, nil
	}
	return {}, bad("unknown capacity operation")
}

decode_binding :: proc(r: q.Record) -> (b: Binding, why: q.Decode_Error) {
	q.require_exact_fields(r, {"active", "policy", "bound", "generation", "revoked",
	                          "watermark", "changeOp", "changeKey", "changePolicy", "changePrior"}) or_return
	b.active = flag(r, "active") or_return
	b.revoked = flag(r, "revoked") or_return
	b.policy = number(r, "policy", u64) or_return
	b.bound = number(r, "bound", u64) or_return
	b.generation = number(r, "generation", u64) or_return
	b.watermark = number(r, "watermark", i64) or_return
	b.change_op = str_field(r, "changeOp") or_return
	b.change_key = number(r, "changeKey", u64) or_return
	b.change_policy = number(r, "changePolicy", u64) or_return
	b.change_prior = number(r, "changePrior", u64) or_return
	return b, nil
}

decode_item :: proc(r: q.Record) -> (o: Item, why: q.Decode_Error) {
	q.require_exact_fields(r, {"subject", "id", "request", "second", "policy", "generation",
	                          "stage", "outcome", "attempt", "offered", "receipt", "runNumber"}) or_return
	o.subject = number(r, "subject", int) or_return
	o.id = number(r, "id", u64) or_return
	o.request = number(r, "request", u64) or_return
	o.second = number(r, "second", i64) or_return
	o.policy = number(r, "policy", u64) or_return
	o.generation = number(r, "generation", u64) or_return
	o.stage = str_field(r, "stage") or_return
	o.outcome = str_field(r, "outcome") or_return
	o.attempt = number(r, "attempt", u64) or_return
	o.offered = flag(r, "offered") or_return
	o.receipt = str_field(r, "receipt") or_return
	o.run_number = number(r, "runNumber", u64) or_return
	return o, nil
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (e: Expected, why: q.Decode_Error) {
	image := q.expect_record(q.field_value(row, "image")) or_return
	q.require_exact_fields(image, {"entries", "lastId", "bindings", "items"}) or_return
	e.image.entries = number(image, "entries", int) or_return
	e.image.last_id = number(image, "lastId", u64) or_return
	bindings := q.expect_list(q.field_value(image, "bindings")) or_return
	items := q.expect_list(q.field_value(image, "items")) or_return
	if len(bindings) != len(e.image.bindings) || len(items) > MAX_TRACKED {
		return {}, bad("image outside replay window")
	}
	for value, i in bindings {
		r := q.expect_record(value) or_return
		e.image.bindings[i] = decode_binding(r) or_return
	}
	for value, i in items {
		r := q.expect_record(value) or_return
		e.image.items[i] = decode_item(r) or_return
	}
	e.image.item_count = len(items)

	out := q.expect_record(q.field_value(row, "output")) or_return
	q.require_exact_fields(out, {"failure", "resultId", "changed", "debt", "stable", "coveredBefore"}) or_return
	e.output.failure = str_field(out, "failure") or_return
	e.output.result_id = number(out, "resultId", u64) or_return
	e.output.changed = flag(out, "changed") or_return
	e.output.debt = number(out, "debt", int) or_return
	e.output.stable = flag(out, "stable") or_return
	e.output.covered_before = flag(out, "coveredBefore") or_return
	return e, nil
}

authority :: proc(r: ^Run, image: ^jobs.Image, subject: int) -> (jobs.Authority, bool) {
	s := r.subjects[subject]
	view, why := tp.get(r.topics, s.bot, s.topic)
	if why != .None {return {}, false}
	live := jobs.Authority{subject = s, policy = view.revision, active = view.life == .Active}
	if b := jobs.binding(image, s); b != nil {live.generation = b.generation}
	return live, true
}

create_bindings :: proc(r: ^Run, image: ^jobs.Image) -> bool {
	for id, i in ([2]string{"0123456789abcdef0123456789abcdef", "abcdef0123456789abcdef0123456789"}) {
		live := authority(r, image, i) or_return
		result := jobs.binding_add(image, live, {
			owner = "local", name = "fixture", task = "inspect", workflow = "job",
			id = id, revision = 1, policy = .Queue, cap = 1, step_minutes = 1,
		}, {})
		if result != (jobs.Result{.None, 1, true}) {return false}
	}
	return true
}

material :: proc(live: jobs.Authority, b: ^jobs.Binding, request: u64, second: i64) -> jobs.Occurrence {
	item := jobs.Occurrence{
		subject = live.subject, second = second, fired_at = second, payload = "{}", inputs = "{}",
		pins = {policy = live.policy, generation = live.generation, schedule = b.record.revision,
		        link = b.record.link, input_digest = wb.sha256({123, 125})},
	}
	if request != 0 {item.manual = {action = .Run, id = request, base = 1}}
	return item
}

seed_admit :: proc(image: ^jobs.Image, live: jobs.Authority, key: u64) -> (u64, bool) {
	b := jobs.binding(image, live.subject)
	if b == nil {return 0, false}
	result := jobs.admit(image, live, material(live, b, key, 1))
	if result.failure != .None || !result.changed || result.id == 0 {return 0, false}
	o := jobs.occurrence(image, live.subject, result.id)
	if o == nil || o.stage != .Queued {return 0, false}
	return result.id, true
}

seed_mark :: proc(image: ^jobs.Image, live: jobs.Authority, id: u64) -> (u64, bool) {
	result := jobs.claim(image, live, id)
	if result.failure != .None || !result.changed || result.id == 0 {return 0, false}
	o := jobs.occurrence(image, live.subject, id)
	if o == nil || o.stage != .Claimed || o.attempt != result.id {return 0, false}
	if jobs.offer_mark(image, live.subject, id, o.attempt, true) != (jobs.Result{.None, id, true}) {
		return 0, false
	}
	return o.attempt, true
}

seed_prefix :: proc(r: ^Run) -> bool {
	live: [2]jobs.Authority
	for i in 0 ..< len(live) {
		live[i] = authority(r, r.image, i) or_return
	}
	for i in 0 ..< PREFIX_JOBS {
		owner := live[i % len(live)]
		key := u64(i + 1)
		// The backing receipt buffers live through cleanup of the image.
		receipt := fmt.bprintf(r.storage.receipts[i][:], "prefix-%d", key)
		id := seed_admit(r.image, owner, 100 + key) or_return
		attempt := seed_mark(r.image, owner, id) or_return
		if jobs.dispatched(r.image, owner.subject, id, attempt, receipt, key) != (jobs.Result{.None, id, true}) ||
		   jobs.finish(r.image, owner.subject, id, attempt, receipt, key, .Succeeded) != (jobs.Result{.None, id, true}) {
			return false
		}
	}
	return r.image.entry_count == BASE_ENTRIES && r.image.occurrence_count == PREFIX_JOBS &&
	       r.image.last_id == BASE_ID
}

make_legacy :: proc(r: ^Run) -> bool {
	// Produce the tail at low occupancy using the same public calls. Then
	// concatenate the two histories as a v1 fixture, rebasing all journal
	// identities together. It enters replay only after strict codec decode.
	tail, err := new(jobs.Image)
	if err != nil {return false}
	defer free(tail)
	if !create_bindings(r, tail) {return false}
	a := authority(r, tail, 0) or_return
	b := authority(r, tail, 1) or_return
	refused := seed_admit(tail, a, 3) or_return
	attempt := seed_mark(tail, a, refused) or_return
	if jobs.refuse_offer(tail, a.subject, refused, attempt) != (jobs.Result{.None, refused, true}) {
		return false
	}
	marked := seed_admit(tail, a, 1) or_return
	if _, ok := seed_mark(tail, a, marked); !ok {return false}
	if _, ok := seed_admit(tail, b, 1); !ok {return false}

	source := r.image
	if tail.occurrence_count != 3 || tail.entry_count != 9 || tail.last_id != 12 ||
	   source.occurrence_count + tail.occurrence_count > jobs.MAX_OCCURRENCES ||
	   source.entry_count + tail.entry_count > jobs.MAX_RECORDS ||
	   tail.last_id > max(u64) - source.last_id {
		return false
	}
	offset := source.last_id
	for o in tail.occurrences[:tail.occurrence_count] {
		if o.id == 0 || o.id > tail.last_id || o.attempt > tail.last_id {return false}
		next := o
		next.id += offset
		if next.attempt != 0 {next.attempt += offset}
		source.occurrences[source.occurrence_count] = next
		source.occurrence_count += 1
	}
	for e in tail.entries[:tail.entry_count] {
		if e.occurrence == 0 || e.occurrence >= e.sequence || e.sequence > tail.last_id ||
		   e.attempt > tail.last_id {return false}
		next := e
		next.occurrence += offset
		next.sequence += offset
		if next.attempt != 0 {next.attempt += offset}
		source.entries[source.entry_count] = next
		source.entry_count += 1
	}
	source.last_id += tail.last_id

	if virtual.arena_init_growing(&r.storage.legacy) != nil {return false}
	r.storage.legacy_ready = true
	allocator := virtual.arena_allocator(&r.storage.legacy)
	wire, encoded := store.encode(source, HEADER, allocator)
	if encoded != .None {return false}
	decoded, alloc_error := new(jobs.Image)
	if alloc_error != nil {return false}
	if store.decode(wire[:], decoded, HEADER, allocator) != .None {
		free(decoded)
		return false
	}
	free(source)
	r.image = decoded
	return true
}

observe :: proc(r: ^Run) -> bool {
	image := r.image
	if image.binding_count != len(r.subjects) ||
	   image.entry_count < BASE_ENTRIES || image.entry_count > jobs.MAX_RECORDS ||
	   image.occurrence_count < PREFIX_JOBS || image.occurrence_count > PREFIX_JOBS + MAX_TRACKED {
		return false
	}
	view := Image{entries = image.entry_count - BASE_ENTRIES, last_id = image.last_id,
	              item_count = image.occurrence_count - PREFIX_JOBS}
	for s, i in r.subjects {
		live := authority(r, image, i) or_return
		row := jobs.binding(image, s)
		if row == nil {return false}
		change_op := ""
		#partial switch row.change.request.action {
		case .Invalid:
		case .Rebind: change_op = "rebind"
		case .Revoke: change_op = "revoke"
		case: return false
		}
		view.bindings[i] = {
			active = live.active, revoked = row.revoked, policy = u64(live.policy),
			bound = u64(row.policy), generation = row.generation, watermark = row.watermark,
			change_op = change_op, change_key = row.change.request.id,
			change_policy = u64(row.change.policy), change_prior = row.change.prior,
		}
	}
	debt := 0
	for o, i in image.occurrences[:image.occurrence_count] {
		#partial switch o.stage {
		case .Queued: debt += 3
		case .Claimed: debt += 2
		case .Dispatched: debt += 1
		}
		if i < PREFIX_JOBS {
			if o.stage != .Finished {return false}
			continue
		}
		subject := 0
		if o.subject == r.subjects[1] {subject = 1}
		else if o.subject != r.subjects[0] {return false}
		view.items[i - PREFIX_JOBS] = {
			subject = subject, id = o.id, request = o.manual.id, second = o.second,
			policy = u64(o.pins.policy), generation = o.pins.generation, stage = STAGES[o.stage],
			outcome = OUTCOMES[o.outcome], attempt = o.attempt, offered = o.offer_started,
			receipt = o.event_receipt, run_number = o.run_number,
		}
	}
	r.got.image, r.got.output.debt = view, debt
	return true
}

cleanup :: proc(r: ^Run) {
	if r.image != nil {free(r.image)}
	tp.state_free(r.topics)
	if r.storage != nil {
		if r.storage.legacy_ready {virtual.arena_destroy(&r.storage.legacy)}
		free(r.storage)
	}
	r^ = {}
}

apply_init :: proc(r: ^Run, a: Input) -> bool {
	if a.op != .Init && a.op != .Init_Legacy {return false}
	cleanup(r)
	storage, storage_error := new(Storage)
	if storage_error != nil {return false}
	r.storage = storage
	image, image_error := new(jobs.Image)
	if image_error != nil {return false}
	r.image = image
	topics, ok := tp.state_new()
	if !ok {return false}
	r.topics = topics
	for name, i in ([2]string{"topic:alpha", "topic:beta"}) {
		topic := wb.topic_make(name) or_return
		r.subjects[i] = {device = HEADER.owner.device, inode = HEADER.owner.inode,
		                 bot = BOT, topic = topic, kind = .Upkeep}
		created := tp.apply(topics, {
			bot = BOT, target = topic, key = {BOT, topic, 0}, order = topics.order,
			op = tp.Create{title = name},
		})
		if created.reason != .None {return false}
	}
	if !create_bindings(r, image) || !seed_prefix(r) {return false}
	if a.op == .Init_Legacy && !make_legacy(r) {return false}
	if !observe(r) {return false}
	r.got.output.failure = "None"
	r.got.output.stable = true
	r.got.output.covered_before = r.got.image.entries + r.got.output.debt <= WINDOW
	return r.got.output.covered_before == (a.op == .Init)
}

topic_control :: proc(r: ^Run, live: jobs.Authority, op: Op) -> (jobs.Result, bool) {
	action: tp.Op
	if op == .Pause {action = tp.Pause{}} else {action = tp.Resume{}}
	s := live.subject
	result := tp.apply(r.topics, {
		bot = s.bot, target = s.topic, key = {s.bot, s.topic, live.policy}, order = r.topics.order, op = action,
	})
	#partial switch result.reason {
	case .None: return {.None, 0, result.view.revision != live.policy}, true
	case .Illegal_Transition: return {.Conflict, 0, false}, true
	case: return {}, false
	}
}

apply_command :: proc(r: ^Run, a: Input) -> (jobs.Result, bool) {
	image := r.image
	live, ok := authority(r, image, a.subject)
	if !ok {return {}, false}
	if a.grant != 0 {live.generation = a.grant}
	b := jobs.binding(image, live.subject)
	if b == nil {return {}, false}
	switch a.op {
	case .Init, .Init_Legacy: return {}, false
	case .Pause, .Resume: return topic_control(r, live, a.op)
	case .Fence: return jobs.fence(image, b, live), true
	case .Rebind, .Revoke:
		action := jobs.Action.Rebind if a.op == .Rebind else jobs.Action.Revoke
		return jobs.grant_update(image, live, {action = action, id = u64(a.key), base = 1}), true
	case .Admit_Queued:
		request := u64(a.key) if a.key > 0 else 0
		second := i64(1) if a.key > 0 else i64(-a.key)
		return jobs.admit(image, live, material(live, b, request, second)), true
	case .Admit_Skip, .Admit_Overlap:
		outcome := jobs.Outcome.Collapsed if a.op == .Admit_Skip else jobs.Outcome.Overlap
		return jobs.admit(image, live, material(live, b, 0, i64(a.key)), outcome), true
	case .Claim, .Offer_Open, .Offer_Close, .Dispatch, .Dispatch_Refused, .Finish,
	     .Fence_Queued, .Fence_Unoffered, .Refuse_Offer:
		// Select the actual occurrence ID at the trace index. The public call
		// receives that ID even for a mismatched subject, and owns Missing.
		id, attempt, run_number: u64
		if 0 <= a.key && a.key < r.got.image.item_count {
			id = image.occurrences[PREFIX_JOBS + a.key].id
			if o := jobs.occurrence(image, live.subject, id); o != nil {
				attempt, run_number = o.attempt, o.run_number
			}
		}
		#partial switch a.op {
		case .Claim: return jobs.claim(image, live, id), true
		case .Offer_Open, .Offer_Close:
			return jobs.offer_mark(image, live.subject, id, attempt, a.op == .Offer_Open), true
		case .Dispatch, .Dispatch_Refused:
			evidence_run := u64(0) if a.op == .Dispatch_Refused else u64(1)
			return jobs.dispatched(image, live.subject, id, attempt, TRACE_RECEIPT, evidence_run), true
		case .Finish:
			outcome := jobs.Outcome.Refused if run_number == 0 else jobs.Outcome.Succeeded
			return jobs.finish(image, live.subject, id, attempt, TRACE_RECEIPT, run_number, outcome), true
		case .Fence_Queued: return jobs.fence_queued(image, live.subject, id), true
		case .Fence_Unoffered: return jobs.fence_unoffered(image, live.subject, id, attempt), true
		case .Refuse_Offer: return jobs.refuse_offer(image, live.subject, id, attempt), true
		case: return {}, false
		}
	case: return {}, false
	}
}

apply_step :: proc(r: ^Run, a: Input) -> bool {
	if r.image == nil {return false}
	before := r.got.image
	covered_before := before.entries + r.got.output.debt <= WINDOW
	result := apply_command(r, a) or_return
	if !observe(r) {return false}
	r.got.output.failure = FAILURES[result.failure]
	r.got.output.result_id, r.got.output.changed = result.id, result.changed
	r.got.output.stable = r.got.image == before
	r.got.output.covered_before = covered_before
	return true
}

compare_binding :: proc(diff: ^[dynamic]q.Field_Diff, want, got: Binding) -> bool {
	ok := q.check_field(diff, "binding.active", want.active, got.active)
	ok = q.check_field(diff, "binding.revoked", want.revoked, got.revoked) && ok
	ok = q.check_field(diff, "binding.policy", want.policy, got.policy) && ok
	ok = q.check_field(diff, "binding.bound", want.bound, got.bound) && ok
	ok = q.check_field(diff, "binding.generation", want.generation, got.generation) && ok
	ok = q.check_field(diff, "binding.watermark", want.watermark, got.watermark) && ok
	ok = q.check_field(diff, "binding.changeOp", want.change_op, got.change_op) && ok
	ok = q.check_field(diff, "binding.changeKey", want.change_key, got.change_key) && ok
	ok = q.check_field(diff, "binding.changePolicy", want.change_policy, got.change_policy) && ok
	ok = q.check_field(diff, "binding.changePrior", want.change_prior, got.change_prior) && ok
	return ok
}

compare_item :: proc(diff: ^[dynamic]q.Field_Diff, want, got: Item) -> bool {
	ok := q.check_field(diff, "item.subject", want.subject, got.subject)
	ok = q.check_field(diff, "item.id", want.id, got.id) && ok
	ok = q.check_field(diff, "item.request", want.request, got.request) && ok
	ok = q.check_field(diff, "item.second", want.second, got.second) && ok
	ok = q.check_field(diff, "item.policy", want.policy, got.policy) && ok
	ok = q.check_field(diff, "item.generation", want.generation, got.generation) && ok
	ok = q.check_field(diff, "item.stage", want.stage, got.stage) && ok
	ok = q.check_field(diff, "item.outcome", want.outcome, got.outcome) && ok
	ok = q.check_field(diff, "item.attempt", want.attempt, got.attempt) && ok
	ok = q.check_field(diff, "item.offered", want.offered, got.offered) && ok
	ok = q.check_field(diff, "item.receipt", want.receipt, got.receipt) && ok
	ok = q.check_field(diff, "item.runNumber", want.run_number, got.run_number) && ok
	return ok
}

compare :: proc(r: ^Run, e: Expected, diff: ^[dynamic]q.Field_Diff) -> bool {
	want, got := e.image, r.got.image
	ok := q.check_field(diff, "image.entries", want.entries, got.entries)
	ok = q.check_field(diff, "image.lastId", want.last_id, got.last_id) && ok
	ok = q.check_field(diff, "image.items.length", want.item_count, got.item_count) && ok
	for b, i in want.bindings {
		ok = compare_binding(diff, b, got.bindings[i]) && ok
	}
	for o, i in want.items[:want.item_count] {
		ok = compare_item(diff, o, got.items[i]) && ok
	}
	wo, go := e.output, r.got.output
	ok = q.check_field(diff, "output.failure", wo.failure, go.failure) && ok
	ok = q.check_field(diff, "output.resultId", wo.result_id, go.result_id) && ok
	ok = q.check_field(diff, "output.changed", wo.changed, go.changed) && ok
	ok = q.check_field(diff, "output.debt", wo.debt, go.debt) && ok
	ok = q.check_field(diff, "output.stable", wo.stable, go.stable) && ok
	ok = q.check_field(diff, "output.coveredBefore", wo.covered_before, go.covered_before) && ok
	return ok
}

main :: proc() {
	driver := q.Driver(Run, Expected, Input){
		name = "topic-jobs-capacity", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = proc(a: Input) -> string {return OP_NAMES[a.op]}, cleanup = cleanup,
	}
	os.exit(q.run_cli(driver))
}
