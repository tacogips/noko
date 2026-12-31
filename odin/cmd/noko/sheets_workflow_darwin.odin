#+build darwin
package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:mem"
import "core:strings"
import "core:time"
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
                        a: mem.Allocator) -> (office.Prepared, office.Status) {
	buffer: [len(spec.Option)]spec.Operand
	selection, valid := fp.sheets_selection(view, &buffer)
	if !valid || read_path != view.options[.Input_File] {return {}, .Invalid_Argument}
	inputs: office.Inputs
	if read_path != "" {
		verified, status := office.read_saved_input(read_path, view.input_sha256, office.SHEETS_SAVED_INPUT_LIMIT, live, a)
		if status != .Ok {return {}, status}
		inputs = verified
	}
	defer {
		if len(inputs.bytes) != 0 {mem.zero_explicit(raw_data(inputs.bytes), len(inputs.bytes))}
		delete(inputs.bytes, a)
	}
	return office.prepare_saved(selection, inputs, a)
}

@(private)
sheets_granted_approval :: proc(reviews: ^review.Store, g: ^rh.Sheets_Grant, subject: review.Subject,
                                 fresh: bool) -> (review.Approval, bool) {
	id: review.ID
	confirmation: review.Digest
	_, id_ok := hex.decode_into_buffer(transmute([]u8)g.apply, id[:])
	_, confirm_ok := hex.decode_into_buffer(transmute([]u8)g.confirm, confirmation[:])
	if !id_ok || !confirm_ok || id == {} || confirmation == {} {return {}, false}
	approval, valid := review.inspect(reviews, id, subject, confirmation, sheets_now(nil), fresh)
	return approval, valid && approval.id == id && approval.commitment != {}
}

@(private)
sheets_sample :: proc(a: ^Sheets_Account, g: ^rh.Sheets_Grant, subject: review.Subject,
                       fresh: bool, reviews: ^review.Store) -> ([32]u8, review.Approval, bool) {
	approval: review.Approval
	if spec.identity(g.operation).effect == .Change {
		checked, valid := sheets_granted_approval(reviews, g, subject, fresh)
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
	prepared, status := sheets_prepare(view, g.read_grant, {}, a)
	if status != .Ok {return {}, false}
	defer office.prepared_destroy(&prepared)
	request := office.saved_request(&prepared)
	subject, valid := sheets_subject(&account, view, g.read_grant, p, request)
	if !valid {return {}, false}
	reviews: review.Store
	change := request.identity.effect == .Change
	if change {
		store, opened_review := review.open_at(account.store.app, .Sheets, false)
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
	request := office.saved_request(prepared)
	current, valid := sheets_subject(guard.account, view, g.read_grant, work.connector.preview, request)
	if !valid || current != guard.subject {return false}
	guard.claim_attempted = true
	claim, won := review.consume(guard.reviews, guard.approval.id, current, guard.approval.confirmation,
	                            guard.physical, {request.body, request.upload}, sheets_now(nil))
	if !won {return false}
	guard.claimed, guard.claim_won = claim, true
	return sheets_guard_active(ctx) && review.dispatch_matches(guard.reviews, &guard.claimed)
}

@(private)
sheets_physical :: proc(work: rh.Native_Connector_Dispatch) -> review.Physical {
	t := work.ticket
	return {policy = review.Digest(work.policy), device = u64be(work.device), inode = u64be(work.inode),
	        run = u64be(t.run_id), step = u32be(t.step), serial = u32be(t.serial), wave = u32be(t.wave), item = u32be(t.item)}
}

@(private)
sheets_receipt :: proc(id: spec.ID, outcome: office.Outcome, complete: bool, bytes: []u8) -> (review.Receipt, rh.Native_Result) {
	receipt: review.Receipt
	switch {
	case outcome.status == .Ok && complete:
		receipt.state = .Applied
		provider, count := office.sheets_saved_receipt_fields(id, bytes)
		receipt.id, receipt.count, receipt.bytes = provider, u64be(count), u64be(len(bytes))
		h: sha2.Context_256
		sha2.init_256(&h)
		sha2.update(&h, bytes)
		receipt.result = sheets_hash_finish(&h)
		return receipt, .Ok
	case outcome.status != .Outcome_Unknown && outcome.http >= 400 && outcome.http < 500:
		receipt.state = .Rejected
		return receipt, .Failed
	case outcome.status == .Transport_Failure && outcome.http == 0:
		receipt.state = .Not_Sent
		return receipt, .Failed
	case outcome.status == .Ok || outcome.http >= 200 && outcome.http < 300:
		receipt.state = .Accepted_Unread
	case:
		receipt.state = .Unknown
	}
	return receipt, .Lost
}

@(private)
sheets_workflow_run :: proc(work: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	return sheets_workflow_dispatch(work, out, a, nil)
}

// The production CLI passes nil. The native test supplies loopback-only TLS
// grants to the same owned clients. No shipping CLI input can select a peer.
@(private)
sheets_workflow_dispatch :: proc(work: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator,
                                 test: ^transport.Test_Setup) -> (int, rh.Native_Result) {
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
	state := Sheets_Guard{account = &account, dispatch = work, env = &token_env, physical = sheets_physical(work.connector)}
	token_env.ctx, token_env.admission = &state, {&state, sheets_refresh_allowed}
	prepared, status := sheets_prepare(view, g.read_grant, {&state, sheets_guard_live}, a)
	if status != .Ok {return 0, .Stopped if !sheets_guard_active(&state) else .Refused}
	defer office.prepared_destroy(&prepared)
	request := office.saved_request(&prepared)
	subject, valid := sheets_subject(&account, view, g.read_grant, work.connector.preview, request)
	if !valid {return 0, .Refused}
	reviews: review.Store
	reviews_open := false
	defer if reviews_open {_ = review.close(&reviews)}
	if change {
		opened_store, review_ready := review.open_at(account.store.app, .Sheets, false)
		if !review_ready {return 0, .Refused}
		reviews, reviews_open = opened_store, true
		state.reviews = &reviews
	}
	seal, approval, bound := sheets_sample(&account, &g, subject, true, &reviews)
	if !bound || seal != work.service_binding {return 0, .Refused}
	state.approval, state.subject = approval, subject
	if !sheets_guard_live(&state) {return 0, .Stopped if !sheets_guard_active(&state) else .Refused}
	token_route, registered := registry.find(google.SERVICE)
	if !registered || transport.client_open(&token_client, {hosts = token_route.hosts, test = test}) != .None ||
	   transport.client_open(&sheet_client, {hosts = {spec.SHEETS_HOST}, test = test}) != .None {return 0, .Failed}
	env := office.Env{google = &token_env, client = &sheet_client, cancel = cancel}
	guard := office.Guard{
		ctx = &state, deadline = deadline, cancel = cancel, login = auth.Login(account.store.binding.login),
		active = sheets_guard_active, live = sheets_guard_live, acquire = sheets_acquire, lease_live = sheets_lease_live,
		claim = sheets_claim,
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
	if change && state.claim_attempted {
		if !state.claim_won || !review.dispatch_matches(&reviews, &state.claimed) {return 0, .Lost}
		receipt, effect := sheets_receipt(view.operation, outcome, complete, bytes)
		if !review.finish(&reviews, &state.claimed, receipt) ||
		   !review.discard_body(&reviews, state.approval.id, state.subject) {return 0, .Lost}
		result = effect
	} else if change {
		if outcome.status == .Ok {return 0, .Lost}
		return 0, .Stopped if !sheets_guard_active(&state) else .Refused
	} else if outcome.status == .Ok && complete {
		result = .Ok
	} else if !state.lease_issued && (outcome.status == .Sign_In || outcome.status == .Cancelled) {
		result = .Refused if sheets_guard_active(&state) else .Stopped
	}
	live := result == .Ok && sheets_guard_live(&state)
	reviews_closed := !reviews_open || review.close(&reviews)
	reviews_open = false
	store_closed := gmail_workflow_store_close(&account.store)
	if result != .Ok {return 0, result}
	if !live || !reviews_closed || !store_closed || !sheets_guard_active(&state) {
		return 0, .Lost if change else .Failed
	}
	return copy(out, bytes), .Ok
}
