#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import auth "../../connectors/auth"
import google "../../connectors/google"
import office "../../connectors/googledocs"
import spec "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import core "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
sheets_prepare :: proc(view: fp.Sheets_View, read_path: string, live: transport.Live_Admission,
                        input: ^office.Saved_Input, a: mem.Allocator) -> (office.Prepared, office.Status) {
	buffer: [len(spec.Option)]spec.Operand
	selection, valid := fp.sheets_selection(view, &buffer)
	if !valid || read_path != view.options[.Input_File] {return {}, .Invalid_Argument}
	handle, status := office_open_input(read_path, view.input_sha256, office.SHEETS_SAVED_INPUT_LIMIT, live, a)
	if status != .Ok {return {}, status}
	input^ = handle
	return office.prepare_saved(selection, office_input_view(input), a)
}

@(private)
sheets_granted_approval :: proc(reviews: ^review.Store, g: ^rh.Sheets_Grant, subject: ^review.Subject,
                                 fresh: bool) -> (review.Approval, bool) {
	id: review.ID
	confirmation: review.Digest
	if !review.hex_decode(g.apply, id[:]) || !review.hex_decode(g.confirm, confirmation[:]) {return {}, false}
	return office_review_inspect(reviews, id, confirmation, subject, fresh, sheets_now(nil))
}

@(private)
sheets_sample :: proc(a: ^Sheets_Account, g: ^rh.Sheets_Grant, subject: review.Subject,
                       fresh: bool, reviews: ^review.Store) -> ([32]u8, review.Approval, bool) {
	subject := subject
	approval: review.Approval
	if spec.identity(g.operation).effect == .Change {
		checked, valid := sheets_granted_approval(reviews, g, &subject, fresh)
		if !valid {return {}, {}, false}
		approval = checked
	}
	if !sheets_account_live(a) {return {}, {}, false}
	seal, sealed := sheets_slot_seal(subject, g, approval.commitment)
	return seal, approval, sealed
}

@(private)
sheets_workflow_bind :: proc(view: fp.Sheets_View, g: ^rh.Sheets_Grant, p: rh.Native_Connector_Preview,
                             fresh: bool) -> ([32]u8, bool) {
	if !rh.sheets_matches(g, view) || !sheets_preview_valid(p) {return {}, false}
	a := context.allocator
	home, found := sheets_home(a)
	defer delete(home, a)
	if !found {return {}, false}
	account, opened := sheets_account_open(home, view.account, view.operation)
	if !opened {return {}, false}
	defer if account.store.app_open {_ = gmail_workflow_store_close(&account.store)}
	row := spec.identity(view.operation)
	change := row.effect == .Change
	subject := review.Subject{family = .Sheets, operation = row.qualified, principal = account.seal,
	                          binding = account.seal, preview = sheets_preview_seal(p)}
	if fresh || !change {
		input: office.Saved_Input
		prepared, status := sheets_prepare(view, g.read_grant, {}, &input, a)
		closed := office.saved_input_close(&input)
		if status != .Ok || !closed {
			office.prepared_destroy(&prepared)
			return {}, false
		}
		defer office.prepared_destroy(&prepared)
		headers: [4]http.Field
		scratch: [80]u8
		request, projected := office.saved_request(&prepared, &headers, &scratch)
		if !projected {return {}, false}
		checked, valid := sheets_subject(&account, view, g.read_grant, p, request)
		if !valid {return {}, false}
		subject = checked
	}
	reviews: review.Store
	if change {
		store, opened_review := review.open_at(account.store.app, false)
		if !opened_review {return {}, false}
		reviews = store
	}
	seal, _, bound := sheets_sample(&account, g, subject, fresh, &reviews)
	reviews_closed := !change || review.close(&reviews)
	account_closed := gmail_workflow_store_close(&account.store)
	if !bound || !reviews_closed || !account_closed {return {}, false}
	return seal, true
}

@(private)
sheets_claim :: proc(ctx: rawptr, prepared: ^office.Prepared) -> bool {
	guard := (^Sheets_Guard)(ctx)
	if guard.reviews == nil || guard.claim_attempted || !sheets_guard_live(ctx) {return false}
	work := guard.dispatch
	view := work.view.(fp.Sheets_View)
	g := work.grant.service.(rh.Sheets_Grant)
	headers: [4]http.Field
	scratch: [80]u8
	request, projected := office.saved_request(prepared, &headers, &scratch)
	if !projected {return false}
	current, valid := sheets_subject(guard.account, view, g.read_grant, work.connector.preview, request)
	if !valid || current != guard.subject {return false}
	guard.claim_attempted = true
	claim, won := review.consume(guard.reviews, guard.approval.id, guard.approval.confirmation, current,
	                            guard.physical, {request.body, request.upload}, {ctx, sheets_now, sheets_guard_live})
	if !won {return false}
	guard.claimed, guard.claim_won = claim, true
	return true
}

@(private)
sheets_claimed_live :: proc(ctx: rawptr) -> bool {
	guard := (^Sheets_Guard)(ctx)
	return guard.claim_won && review.dispatch_matches(guard.reviews, guard.subject, guard.claimed, guard.physical)
}

@(private)
sheets_finish :: proc(ctx: rawptr, outcome: office.Outcome, bytes: []u8) -> bool {
	guard := (^Sheets_Guard)(ctx)
	receipt := office_review_receipt(outcome, bytes, guard.capacity)
	if receipt.state == .Applied {
		provider, count := office.sheets_saved_receipt_fields(guard.dispatch.view.(fp.Sheets_View).operation, bytes)
		receipt.id, receipt.count = provider, u64be(count)
	}
	guard.receipt_durable = review.finish(guard.reviews, guard.subject, guard.claimed, receipt)
	return guard.receipt_durable
}

@(private)
sheets_workflow_run :: proc(work: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	return sheets_workflow_dispatch(work, out, a, workflow_client_open, nil)
}

// The dispatcher owns both stationary clients. The private opener
// initializes them synchronously for the admitted hosts.
@(private)
sheets_workflow_dispatch :: proc(work: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator,
                                 open_client: Workflow_Client_Open, open_ctx: rawptr) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(work) || work.op != .Sheets {return 0, .Refused}
	view, typed := work.view.(fp.Sheets_View)
	g, granted := work.grant.service.(rh.Sheets_Grant)
	if !typed || !granted || !rh.sheets_matches(&g, view) {return 0, .Refused}
	if !work.active(work.live_ctx) {return 0, .Stopped}
	home, found := sheets_home(a)
	defer delete(home, a)
	if !found {return 0, .Refused}
	account, opened := sheets_account_open(home, view.account, view.operation)
	if !opened {return 0, .Refused}
	defer if account.store.app_open {_ = gmail_workflow_store_close(&account.store)}
	change := spec.identity(view.operation).effect == .Change
	token_client, sheet_client: transport.Client
	defer transport.client_close(&token_client)
	defer transport.client_close(&sheet_client)
	budget := 120 * time.Second if change else 30 * time.Second
	cap := time.tick_add(work.started, budget)
	deadline := cap if time.tick_diff(cap, work.deadline) > 0 else work.deadline
	cancel := (^transport.Cancel)(work.cancel)
	// lifetime: the adapters borrow the local auth store, clients and guard
	// until execute_saved returns synchronously.
	token_env := google.Env{store = &account.store.credentials, client = &token_client, cancel = cancel,
	                       deadline = deadline, exact_refresh_scope = account.scope, refresh_exact_scope_set = true,
	                       now = sheets_now}
	state := Sheets_Guard{account = &account, dispatch = work, env = &token_env, physical = office_review_physical(work.connector), capacity = len(out)}
	token_env.ctx, token_env.admission = &state, {&state, sheets_refresh_allowed}
	input: office.Saved_Input
	defer if input.open {_ = office.saved_input_close(&input)}
	prepared, status := sheets_prepare(view, g.read_grant, {&state, sheets_guard_live}, &input, a)
	if input.open {state.input = &input}
	if status != .Ok {return 0, .Stopped if !sheets_guard_active(&state) else .Refused}
	defer office.prepared_destroy(&prepared)
	headers: [4]http.Field
	scratch: [80]u8
	request, projected := office.saved_request(&prepared, &headers, &scratch)
	if !projected {return 0, .Refused}
	subject, valid := sheets_subject(&account, view, g.read_grant, work.connector.preview, request)
	if !valid {return 0, .Refused}
	reviews: review.Store
	reviews_open := false
	defer if reviews_open {_ = review.close(&reviews)}
	if change {
		opened_store, review_ready := review.open_at(account.store.app, false)
		if !review_ready {return 0, .Refused}
		reviews, reviews_open = opened_store, true
		state.reviews = &reviews
	}
	seal, approval, bound := sheets_sample(&account, &g, subject, true, &reviews)
	if !bound || seal != work.service_binding {return 0, .Refused}
	state.approval, state.subject = approval, subject
	if !sheets_guard_live(&state) {return 0, .Stopped if !sheets_guard_active(&state) else .Refused}
	token_route, registered := registry.find(google.SERVICE)
	sheet_hosts := [1]string{spec.SHEETS_HOST}
	if !registered || open_client == nil ||
	   open_client(open_ctx, &token_client, token_route.hosts, context.allocator) != .None ||
	   open_client(open_ctx, &sheet_client, sheet_hosts[:], context.allocator) != .None {return 0, .Failed}
	env := office.Env{google = &token_env, client = &sheet_client, cancel = cancel}
	guard := office.Guard{
		ctx = &state, deadline = deadline, cancel = cancel, login = auth.Login(account.store.binding.login),
		active = sheets_guard_active, live = sheets_guard_live, acquire = sheets_acquire, lease_live = sheets_lease_live,
		claim = sheets_claim, claimed_live = sheets_claimed_live, finish = sheets_finish,
	}
	builder, alloc_err := strings.builder_make_len_cap(0, 4096, a)
	if alloc_err != nil {return 0, .Failed}
	defer {
		if len(builder.buf) != 0 {mem.zero_explicit(raw_data(builder.buf), len(builder.buf))}
		strings.builder_destroy(&builder)
	}
	outcome := office.execute_saved(&env, &prepared, &guard, &builder)
	bytes := transmute([]u8)strings.to_string(builder)
	complete := len(bytes) != 0 && len(bytes) <= len(out) && core.result_valid(.Plugin, 0, bytes)
	result := rh.Native_Result.Failed
	if change {
		if !state.claim_won {
			if !sheets_guard_active(&state) {return 0, .Stopped}
			return 0, .Refused if state.claim_attempted || !state.lease_issued else .Failed
		}
		if !state.receipt_durable || outcome.effect == .Accepted_Unread || outcome.effect == .Unknown ||
		   outcome.status == .Outcome_Unknown || outcome.status == .Ok && !complete {return 0, .Lost}
		if outcome.status == .Ok {result = .Ok}
	} else if outcome.status == .Ok && complete {
		result = .Ok
	} else if !state.lease_issued && (outcome.status == .Sign_In || outcome.status == .Cancelled) {
		result = .Refused if sheets_guard_active(&state) else .Stopped
	}
	live := result == .Ok && sheets_guard_live(&state)
	reviews_closed := !reviews_open || review.close(&reviews)
	reviews_open = false
	input_closed := office.saved_input_close(&input)
	store_closed := gmail_workflow_store_close(&account.store)
	if result != .Ok {return 0, result}
	if !live || !reviews_closed || !input_closed || !store_closed || !sheets_guard_active(&state) {
		return 0, .Lost if change else .Failed
	}
	return copy(out, bytes), .Ok
}
