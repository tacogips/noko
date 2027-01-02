package connector_googledocs

import "core:encoding/json"
import "core:strings"
import auth "../auth"
import google "../google"
import review "../productivityreview"
import transport "../transport"

// All handles and callbacks are owned by the Darwin host and borrow the
// verified step through this one synchronous physical dispatch.
Office_Dispatch :: struct {
	account: ^Saved_Account,
	oauth, api: ^transport.Client,
	policy: Lease_Policy,
	input: ^Saved_Input,
	sink: ^Saved_Sink,
	reviews: ^review.Store,
	preview, rights: review.Digest,
	binding: [32]u8, // sampled at host admission, copied out of the native slot
	apply: review.ID,
	confirm: review.Digest,
	physical: review.Physical,
	save_probe: transport.Save_Probe,
}

@(private)
Office_Run :: struct {
	dispatch: ^Office_Dispatch,
	subject: review.Subject,
	claim: review.Claim,
}

@(private)
office_active :: proc(ctx: rawptr) -> bool {
	return lease_active((^Office_Run)(ctx).dispatch.policy)
}

@(private)
office_live :: proc(ctx: rawptr) -> bool {
	run := (^Office_Run)(ctx)
	d := run.dispatch
	if !office_active(ctx) || !d.policy.live(d.policy.ctx) || !account_roots_live(d.account) {return false}
	if d.input != nil && !saved_input_live(d.input, {ctx, office_active}) {return false}
	return office_active(ctx)
}

@(private)
office_lease :: proc(ctx: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status) {
	d := (^Office_Run)(ctx).dispatch
	if account != d.account.account || need != d.account.binding.need || !office_live(ctx) {return {}, .Replaced}
	return saved_account_lease(d.account, d.oauth, d.policy, rejected)
}

@(private)
office_lease_live :: proc(ctx: rawptr, lease: ^auth.Lease) -> bool {
	d := (^Office_Run)(ctx).dispatch
	return saved_account_lease_live(d.account, d.policy, lease)
}

@(private)
office_now :: proc(ctx: rawptr) -> i64 {
	policy := (^Office_Run)(ctx).dispatch.policy
	return policy.now(policy.ctx)
}

@(private)
office_claim :: proc(ctx: rawptr, prepared: ^Prepared) -> bool {
	run := (^Office_Run)(ctx)
	d := run.dispatch
	if !office_live(ctx) || run.subject.request != saved_commitment(prepared) {return false}
	claim, ok := review.consume(d.reviews, d.apply, d.confirm, run.subject, d.physical,
	                            {prepared.body, prepared.upload}, {ctx, office_now, office_live})
	if ok {run.claim = claim}
	return ok
}

@(private)
office_claim_live :: proc(ctx: rawptr) -> bool {
	run := (^Office_Run)(ctx)
	d := run.dispatch
	return review.dispatch_matches(d.reviews, run.subject, run.claim, d.physical)
}

@(private)
receipt_id :: proc(operation: string, output: []u8, into: ^[128]u8) {
	field := "id"
	switch operation {
	case "docs.document_create", "docs.document_update": field = "documentId"
	case "sheets.spreadsheet_create", "sheets.spreadsheet_update", "sheets.values_append", "sheets.values_update",
	     "sheets.values_clear", "sheets.values_batch_update", "sheets.values_filter_update",
	     "sheets.values_batch_clear", "sheets.values_filter_clear": field = "spreadsheetId"
	}
	tree, st := json.parse(string(output), .JSON, false, context.allocator)
	if st != .None {return}
	defer json.destroy_value(tree, context.allocator)
	object, object_ok := tree.(json.Object)
	if !object_ok {return}
	value, exists := object[field]
	if !exists {return}
	id, text := value.(json.String)
	if !text || !valid_id(string(id)) || len(id) > len(into) {return}
	copy(into[:], id)
}

@(private)
office_finish :: proc(ctx: rawptr, outcome: Outcome, result: []u8) -> bool {
	run := (^Office_Run)(ctx)
	rec: review.Receipt
	switch outcome.effect {
	case .None, .Not_Sent: rec.state = .Not_Sent
	case .Rejected: rec.state = .Rejected
	case .Applied:
		rec.state, rec.result, rec.bytes = .Applied, review.digest(result), u64be(len(result))
		rec.count = 1
		receipt_id(run.subject.operation, result, &rec.id)
	case .Accepted_Unread: rec.state = .Accepted_Unread
	case .Unknown: rec.state = .Unknown
	}
	return review.finish(run.dispatch.reviews, run.subject, run.claim, rec)
}

@(private)
office_sink_live :: proc(ctx: rawptr, sink: Sink) -> bool {
	run := (^Office_Run)(ctx)
	return office_live(ctx) && review.linked(run.dispatch.reviews) &&
	       saved_sink_live(run.dispatch.sink, sink, {ctx, office_active})
}

@(private)
office_sink_commit :: proc(ctx: rawptr, sink: Sink, bytes: []u8) -> transport.Save_Result {
	run := (^Office_Run)(ctx)
	d := run.dispatch
	return saved_sink_commit(d.sink, sink, bytes, d.reviews, run.subject, d.physical, {ctx, office_live}, d.save_probe)
}

// Single composition for Docs, Sheets and Drive workers. Planned file rights
// are checked when opening the handles. The worker checks the actual handles,
// approval, physical ticket and the admission binding again before OAuth.
execute_bound_saved :: proc(plan: ^Prepared, d: ^Office_Dispatch, out: ^strings.Builder) -> Outcome {
	if plan == nil || !plan.ready || d == nil || d.account == nil || d.binding == {} ||
	   d.oauth == nil || d.api == nil || !lease_active(d.policy) {
		return {status = .Admission_Denied}
	}
	run := Office_Run{dispatch = d}
	if !office_live(&run) {return {status = .Admission_Denied}}
	if (plan.input != {}) != (d.input != nil) || (plan.sink.path != "") != (d.sink != nil) {
		return {status = .Admission_Denied}
	}
	if d.input != nil {
		path := d.input.path.path
		values := &plan.request.values
		if (path != values[.Input_File] && path != values[.Json_File] && path != values[.Input]) ||
		   d.input.identity != plan.input || review.Digest(plan.input_digest) != review.digest(d.input.bytes) {
			return {status = .Admission_Denied}
		}
	}
	subject, ok := saved_subject(plan, d.account, d.preview, d.rights)
	if !ok {return {status = .Admission_Denied}}
	run.subject = subject
	mutation := COMMANDS[plan.request.op].change != .None
	approval: review.Approval
	if mutation {
		checked, fresh := review.inspect(d.reviews, d.apply, subject, true, office_now(&run))
		if !fresh || !review.equal(d.confirm, checked.confirmation) {return {status = .Admission_Denied}}
		approval = checked
	} else if d.apply != {} || d.confirm != {} {
		return {status = .Admission_Denied}
	}
	if (mutation || d.sink != nil) && !review.physical_valid(d.physical) {return {status = .Admission_Denied}}
	if saved_binding(subject, approval) != d.binding ||
	   (d.sink != nil && !review.sink_unused(d.reviews, subject, d.physical)) {
		return {status = .Admission_Denied}
	}
	// lifetime: guard, account and clients remain alive until execute_saved returns.
	clock := google.Env{ctx = &run, now = office_now}
	env := Env{google = &clock, client = d.api}
	guard := Guard{
		ctx = &run, deadline = d.policy.deadline, cancel = d.policy.cancel, login = d.account.binding.login,
		active = office_active, live = office_live, acquire = office_lease, lease_live = office_lease_live,
		claim = office_claim, claimed_live = office_claim_live, finish = office_finish,
		sink_live = office_sink_live, sink_commit = office_sink_commit,
	}
	return execute_saved(&env, plan, &guard, out)
}
