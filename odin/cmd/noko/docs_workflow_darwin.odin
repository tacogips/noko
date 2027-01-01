#+build darwin
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import auth "../../connectors/auth"
import gd "../../connectors/googledocs"
import google "../../connectors/google"
import review "../../connectors/productivityreview"
import spec "../../connectors/googledocs/spec"
import tr "../../connectors/transport"
import fc "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
DOCS_FIXTURE :: #config(NOKO_DOCS_FIXTURE, false)

@(private)
docs_fixture_home :: proc(home: string) -> bool {
	if DOCS_FIXTURE {
		return home != "" && home == string(posix.getenv("NOKO_DOCS_FIXTURE_HOME"))
	} else {
		return true
	}
}

@(private)
docs_now :: proc(_: rawptr) -> i64 {
	if DOCS_FIXTURE {
		if now, ok := strconv.parse_i64(string(posix.getenv("NOKO_DOCS_FIXTURE_NOW"))); ok && now > 0 {return now}
		return 0
	} else {
		return gmail_workflow_now(nil)
	}
}

@(private)
docs_fixture_cut :: proc(point: string) {
	if DOCS_FIXTURE {
		if string(posix.getenv("NOKO_DOCS_FIXTURE_CUT")) == point {posix._exit(42)}
	}
}

when DOCS_FIXTURE {
	@(private)
	Docs_Fixture_Peer :: struct {
		roots: cert_store.Store,
		open: bool,
		route: tr.Dedicated_Peer(2),
	}
} else {
	@(private)
	Docs_Fixture_Peer :: struct {
		roots: cert_store.Store,
		open: bool,
	}
}

@(private)
docs_fixture_peer_destroy :: proc(peer: ^Docs_Fixture_Peer) {
	if peer.open {
		cert_store.destroy(&peer.roots)
		peer^ = {}
	}
}

@(private)
docs_fixture_peer :: proc(peer: ^Docs_Fixture_Peer, home: string) -> bool {
	if peer == nil || !mem.check_zero_ptr(peer, size_of(peer^)) {return false}
	when DOCS_FIXTURE {
		if !docs_fixture_home(home) || docs_now(nil) == 0 {return false}
		token_port, token_ok := strconv.parse_u64(string(posix.getenv("NOKO_DOCS_FIXTURE_OAUTH_PORT")))
		docs_port, docs_ok := strconv.parse_u64(string(posix.getenv("NOKO_DOCS_FIXTURE_API_PORT")))
		if !token_ok || !docs_ok || token_port == 0 || docs_port == 0 ||
		   token_port > u64(max(u16)) || docs_port > u64(max(u16)) {return false}
		cert_store.init(&peer.roots)
		peer.open = true
		ca := string(posix.getenv("NOKO_DOCS_FIXTURE_CA"))
		if !resend_fixture_ca(&peer.roots, ca, home) ||
		   !tr.dedicated_pair(&peer.route, {DOCS_OAUTH_HOST, spec.DOCS_HOST},
		                      {u16(token_port), u16(docs_port)}, &peer.roots) {
			docs_fixture_peer_destroy(peer)
			return false
		}
		return true
	} else {
		return true
	}
}

@(private)
docs_client_open :: proc(peer: ^Docs_Fixture_Peer, client: ^tr.Client,
                         hosts: []string, allocator: mem.Allocator) -> tr.Code {
	when DOCS_FIXTURE {
		if peer == nil || !peer.open {return .Invalid_Request}
		return tr.dedicated_open(&peer.route, client, hosts, allocator)
	} else {
		return tr.client_open(client, {hosts = hosts}, allocator)
	}
}

@(private)
Docs_Work :: struct {
	dispatch: ^rh.Native_Dispatch,
	home, account, scope: string,
	deadline: time.Tick,
	cancel: ^tr.Cancel,
	store: ^Gmail_Workflow_Store,
	login: auth.Login,
	need: google.Need,
	oauth: ^google.Env,
	reviews: ^review.Store,
	id: review.ID,
	confirmation: review.Digest,
	subject: review.Subject,
	input: ^gd.Saved_Input,
	claim: review.Claim,
	approval: review.Approval,
	claimed, claim_attempted, receipt_durable: bool,
	capacity: int,
}

@(private)
docs_work_active :: proc(raw: rawptr) -> bool {
	work := (^Docs_Work)(raw)
	return work.dispatch.active(work.dispatch.live_ctx) && !tr.cancelled(work.cancel) &&
	       time.tick_diff(time.tick_now(), work.deadline) > 0
}

@(private)
docs_oauth_active :: proc(raw: rawptr) -> bool {
	work := (^Docs_Work)(raw)
	// auth can hold the account lock. No inspection or host binding here.
	return docs_work_active(raw) && gmail_workflow_store_live(work.store, work.home) &&
	       (work.input == nil || gd.saved_input_live(work.input, {raw, docs_work_active})) && docs_review_live(work)
}

@(private)
docs_work_live :: proc(raw: rawptr) -> bool {
	work := (^Docs_Work)(raw)
	return docs_work_active(raw) && work.dispatch.live(work.dispatch.live_ctx) &&
	       gmail_workflow_store_live(work.store, work.home) &&
	       (work.input == nil || gd.saved_input_live(work.input, {raw, docs_work_active})) && docs_work_active(raw)
}

@(private)
docs_transport_live :: proc(raw: rawptr) -> bool {
	work := (^Docs_Work)(raw)
	return docs_work_live(raw) && docs_review_live(work)
}

@(private)
docs_review_live :: proc(work: ^Docs_Work) -> bool {
	if work.reviews == nil {return true}
	now := docs_now(nil)
	return review.linked(work.reviews) && now >= work.approval.issued && now < work.approval.expires
}

@(private)
docs_claimed_live :: proc(raw: rawptr) -> bool {
	work := (^Docs_Work)(raw)
	return work.claimed && review.dispatch_matches(work.reviews, work.subject, work.claim,
	                                               office_review_physical(work.dispatch.connector))
}

@(private)
docs_lease_live :: proc(raw: rawptr, lease: ^auth.Lease) -> bool {
	work := (^Docs_Work)(raw)
	now := docs_now(nil)
	if lease == nil || lease.access == nil || lease.login != work.login || lease.generation == 0 ||
	   now <= 0 || now > max(i64)-auth.EXPIRY_MARGIN || lease.expires_at <= now+auth.EXPIRY_MARGIN ||
	   !docs_transport_live(raw) {return false}
	sum, status := auth.inspect(&work.store.credentials, google.SERVICE, work.account, include_policy = true)
	defer auth.summary_destroy(&sum)
	return status == .Ok && docs_summary_valid(&sum, work.scope) && sum.login == work.login &&
	       sum.generation == lease.generation && sum.expires_at == lease.expires_at && docs_oauth_active(raw)
}

@(private)
docs_lease_acquire :: proc(raw: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status) {
	work := (^Docs_Work)(raw)
	if account != work.account || need != work.need {return {}, .Scope_Missing}
	if !docs_transport_live(raw) {return {}, .Cancelled}
	left := time.tick_diff(time.tick_now(), work.deadline)
	if left <= 0 {return {}, .Cancelled}
	acquire := google.acquisition(work.oauth, account, rejected)
	acquire.bound = work.login
	acquire.wait = i64(left)
	acquire.cancelled = proc(ctx: rawptr) -> bool {return !docs_work_active((^google.Env)(ctx).ctx)}
	acquire.allows_ctx = work
	acquire.allows = proc(ctx: rawptr, scopes: string) -> bool {
		return scopes == (^Docs_Work)(ctx).scope && docs_oauth_active(ctx)
	}
	lease, sum, status := auth.acquire_with_summary(&work.store.credentials, acquire)
	defer auth.summary_destroy(&sum)
	if status != .Ok || !docs_summary_valid(&sum, work.scope) || sum.login != work.login ||
	   sum.generation != lease.generation || !docs_lease_live(raw, &lease) {
		auth.lease_destroy(&lease)
		#partial switch status {
		case .Cancelled: return {}, .Cancelled
		case .Login_Required: return {}, .Sign_In_Again
		case .Revoked: return {}, .Revoked
		case .Conflict: return {}, .Replaced
		}
		return {}, .Store_Failed
	}
	return lease, .Ok
}

@(private)
docs_effect_claim :: proc(raw: rawptr, prepared: ^gd.Prepared) -> bool {
	work := (^Docs_Work)(raw)
	if work.reviews == nil || work.claim_attempted || !docs_transport_live(raw) {return false}
	work.claim_attempted = true
	view, valid := work.dispatch.view.(fp.Docs_View)
	if !valid {return false}
	request, subject, projected := docs_request(prepared, &view, office_input_view(work.input).input, work.subject.binding, work.subject.preview)
	if !projected || subject != work.subject {return false}
	physical := office_review_physical(work.dispatch.connector)
	docs_fixture_cut("before-claim")
	claim, taken := review.consume(work.reviews, work.id, work.confirmation, subject,
	                               physical, {request.body, request.upload}, {raw, docs_now, docs_work_live})
	if !taken {return false}
	work.claim, work.claimed = claim, true
	docs_fixture_cut("after-claim")
	return true
}

@(private)
docs_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .Docs {return 0, .Refused}
	view, typed := dispatch.view.(fp.Docs_View)
	grant, granted := dispatch.grant.service.(rh.Docs_Grant)
	pin, pinned := docs_preview_digest(dispatch.connector.preview)
	need, scope, registered := docs_need(view.operation)
	if !typed || !granted || !pinned || !registered {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
	if !dispatch.live(dispatch.live_ctx) {return 0, .Refused}
	context.allocator = a
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, block_allocator = a, array_allocator = a)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	home, has_home := os.lookup_env_alloc("HOME", a)
	defer if has_home {delete(home, a)}
	if !has_home || !docs_fixture_home(home) {return 0, .Refused}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return 0, .Refused}
	limit := (120 if spec.identity(view.operation).effect == .Change else 30) * time.Second
	deadline := time.tick_add(dispatch.started, limit)
	if time.tick_diff(dispatch.deadline, deadline) > 0 {deadline = dispatch.deadline}
	work := Docs_Work{dispatch = dispatch, home = home, account = view.account, scope = scope,
	                  deadline = deadline, cancel = (^tr.Cancel)(dispatch.cancel), store = &store, need = need}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	// The output remains in scratch until both the receipt and the last
	// credential/root checks finish and ownership closes successfully.
	data, err := make([]u8, min(len(out), fc.MAX_RESULT_BYTES), a)
	if err != nil {return 0, .Failed}
	defer docs_bytes_destroy(data, a)
	n, result := docs_run_open(work, view, grant, pin, data, a)
	live := result != .Ok || docs_work_live(&work)
	closed := gmail_workflow_store_close(&store)
	if result != .Ok {return 0, result}
	if !closed || !live || !docs_work_active(&work) {
		return 0, .Lost if spec.identity(view.operation).effect == .Change else .Failed
	}
	return copy(out, data[:n]), .Ok
}

@(private)
docs_run_open :: proc(initial: Docs_Work, view: fp.Docs_View, grant: rh.Docs_Grant, pin: review.Digest,
                     result: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	storage := initial
	work := &storage
	view := view
	if !docs_work_active(work) {return 0, .Stopped}
	login, bound := docs_summary(work.store, work.home, work.account, work.scope)
	if !bound {return 0, .Refused}
	work.login = login
	binding := docs_account_digest(work.store, view.operation, view.account, work.scope, login)
	handle, input_status := office_open_input(grant.read_grant, view.input_sha256, spec.DOCS_BODY_LIMIT,
	                                          {work, docs_work_active}, a)
	if input_status != .Ok {return 0, .Refused if docs_work_active(work) else .Stopped}
	defer if handle.open {_ = gd.saved_input_close(&handle)}
	if handle.open {work.input = &handle}
	input := office_input_view(&handle)
	prepared, status := gd.prepare_saved(fp.docs_selection(&view), input, a)
	defer gd.prepared_destroy(&prepared)
	if status != .Ok {return 0, .Refused}
	request, subject, valid := docs_request(&prepared, &view, input.input, binding, pin)
	if !valid {return 0, .Refused}
	work.subject = subject
	is_change := request.identity.effect == .Change
	reviews: review.Store
	reviews_open := false
	defer if reviews_open {_ = review.close(&reviews)}
	commitment: review.Digest
	if is_change {
		if !docs_decode_hex(grant.apply, work.id[:]) || !docs_decode_hex(grant.confirm, work.confirmation[:]) {return 0, .Refused}
		opened: bool
		reviews, opened = review.open_at(work.store.app, false)
		if !opened {return 0, .Refused}
		reviews_open = true
		work.reviews = &reviews
		approval, approved := office_review_inspect(&reviews, work.id, work.confirmation, &subject, true, docs_now(nil))
		if !approved || approval.commitment == {} {return 0, .Refused}
		work.approval = approval
		commitment = approval.commitment
	}
	if docs_slot_digest(subject, commitment) != work.dispatch.service_binding || !docs_work_live(work) {
		return 0, .Refused
	}
	// lifetime: the stationary peer and its roots outlive both clients,
	// including cancellation and worker join within synchronous requests.
	peer: Docs_Fixture_Peer
	defer docs_fixture_peer_destroy(&peer)
	if !docs_fixture_peer(&peer, work.home) {return 0, .Refused}
	oauth_hosts := [1]string{DOCS_OAUTH_HOST}
	api_hosts := [1]string{spec.DOCS_HOST}
	oauth_client, api_client: tr.Client
	if docs_client_open(&peer, &oauth_client, oauth_hosts[:], context.allocator) != .None {return 0, .Failed}
	defer tr.client_close(&oauth_client)
	if docs_client_open(&peer, &api_client, api_hosts[:], context.allocator) != .None {return 0, .Failed}
	defer tr.client_close(&api_client)
	// lifetime: work, OAuth environment, clients and reviews outlive all
	// synchronous hooks and are released only after execute_saved returns.
	oauth := google.Env{store = &work.store.credentials, client = &oauth_client, ctx = work, now = docs_now,
	                   cancel = work.cancel, deadline = work.deadline, exact_refresh_scope = work.scope, refresh_exact_scope_set = true,
	                   admission = {work, docs_oauth_active}}
	work.oauth = &oauth
	env := gd.Env{google = &oauth, client = &api_client, cancel = work.cancel}
	guard := gd.Guard{ctx = work, deadline = work.deadline, cancel = work.cancel, login = work.login,
	                  active = docs_work_active, live = docs_transport_live, acquire = docs_lease_acquire,
	                  lease_live = docs_lease_live, claim = docs_effect_claim,
	                  claimed_live = docs_claimed_live, finish = docs_finish}
	work.capacity = len(result)
	out, alloc_error := strings.builder_make_len_cap(0, min(4096, len(result)), a)
	if alloc_error != nil {return 0, .Failed}
	defer {
		mem.zero_explicit(raw_data(out.buf), len(out.buf))
		strings.builder_destroy(&out)
	}
	outcome := gd.execute_saved(&env, &prepared, &guard, &out)
	if !work.claimed && !docs_work_active(work) {return 0, .Stopped}
	if is_change {
		if !work.claimed && work.claim_attempted {return 0, .Refused}
		if work.claimed && !work.receipt_durable {return 0, .Lost}
		closed := review.close(&reviews)
		reviews_open = false
		work.reviews = nil
		if !closed {return 0, .Lost if work.claimed else .Failed}
	}
	if outcome.status == .Outcome_Unknown || outcome.effect == .Accepted_Unread ||
	   outcome.effect == .Unknown || outcome.status == .Ok && len(out.buf) > len(result) && work.claimed {
		return 0, .Lost
	}
	if outcome.status != .Ok || len(out.buf) > len(result) {return 0, .Failed}
	if !gd.saved_input_close(&handle) {return 0, .Lost if work.claimed else .Failed}
	return copy(result, out.buf[:]), .Ok
}

@(private)
docs_finish :: proc(raw: rawptr, outcome: gd.Outcome, bytes: []u8) -> bool {
	work := (^Docs_Work)(raw)
	docs_fixture_cut("before-receipt")
	receipt := office_review_receipt(outcome, bytes, work.capacity)
	if receipt.state == .Applied {
		receipt.count = 1
		view := work.dispatch.view.(fp.Docs_View)
		id := spec.docs_value(fp.docs_selection(&view), .Document_Id)
		if id == "" {
			if root, err := json.parse(bytes, .JSON, true, context.temp_allocator); err == .None {
				if object, ok := root.(json.Object); ok {
					id, _ = object["documentId"].(string)
				}
			}
		}
		if len(id) <= len(receipt.id) && docs_receipt_id_valid(id) {copy(receipt.id[:], id)}
	}
	work.receipt_durable = review.finish(work.reviews, work.subject, work.claim, receipt)
	if work.receipt_durable {docs_fixture_cut("after-receipt")}
	return work.receipt_durable
}

@(private)
docs_receipt_id_valid :: proc(id: string) -> bool {
	for c in transmute([]u8)id {
		switch c {
		case 'A'..='Z', 'a'..='z', '0'..='9', '_', '-':
		case: return false
		}
	}
	return true
}
