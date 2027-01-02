#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import cal "../../connectors/calendar"
import spec "../../connectors/calendar/spec"
import google "../../connectors/google"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import fr "../../flowrun"
import rh "../../runhost"

@(private)
calendar_commitment :: proc(parts: ..string) -> (digest: review.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for part in parts {
		n := u64be(len(part))
		sha2.update(&hash, (cast(^[8]u8)&n)[:])
		sha2.update(&hash, transmute([]u8)part)
	}
	sha2.final(&hash, digest[:])
	return
}

@(private)
calendar_binding :: proc(v: fp.Calendar_View, store: ^Gmail_Workflow_Store, login_: auth.Login) -> review.Digest {
	if login_ == {} {return {}}
	id := store.binding
	owner := [8]u64be{u64be(posix.geteuid()), u64be(v.version), u64be(id.app_device), u64be(id.app_inode),
		u64be(id.credential_device), u64be(id.credential_inode), u64be(id.google_device), u64be(id.google_inode)}
	login := login_
	scopes, defined := google.scopes_for({.Calendar, cal.saved_access(v.selection)})
	if !defined || len(scopes) != 3 {return {}}
	return calendar_commitment("noko/productivity/calendar/owner/v1", rh.NATIVE_CATALOG_OWNER,
		v.account, spec.get(v.selection.id).name, spec.HOST, "writer" if cal.saved_access(v.selection) == .Writer else "reader", "",
		string((cast(^[size_of(owner)]u8)&owner)[:]), string(login[:]), scopes[0], scopes[1], scopes[2])
}

@(private)
calendar_summary_valid :: proc(v: fp.Calendar_View, s: auth.Summary) -> bool {
	return s.state == .Active && s.login != {} && s.generation != 0 && s.expires_at > 0 &&
	       s.subject == "" && s.policy == "" && cal.saved_scopes(v.selection, s.scopes)
}

@(private)
calendar_preview_shape :: proc(preview: rh.Native_Connector_Preview) -> bool {
	return rh.catalog_coord_valid(preview.snapshot) && rh.catalog_id_valid(preview.step) &&
	       preview.source != {} && preview.instance != {}
}

@(private)
calendar_subject :: proc(v: fp.Calendar_View, preview_: rh.Native_Connector_Preview, request, binding: review.Digest) -> review.Subject {
	preview := preview_
	coord := preview.snapshot
	if !calendar_preview_shape(preview) || binding == {} || request == {} {return {}}
	seq := u64be(coord.sequence)
	seal := calendar_commitment("noko/productivity/calendar/preview/v1", coord.id, preview.step,
		string(preview.snapshot.authority[:]), string((cast(^[8]u8)&seq)[:]), string(preview.source[:]), string(preview.instance[:]))
	return {family = .Calendar, binding = binding, preview = seal, request = request}
}

@(private)
calendar_service_identity :: proc(subject_: review.Subject, p: ^cal.Review_Plan) -> [32]u8 {
	subject := subject_
	base := calendar_commitment("noko/productivity/calendar/dispatch/v1", string(subject.binding[:]),
		string(subject.preview[:]), string(subject.request[:]))
	if p == nil {return ([32]u8)(base)}
	return ([32]u8)(calendar_commitment("noko/productivity/calendar/approved-dispatch/v1", string(base[:]),
		string(p.id[:]), string(p.confirmation[:]), string(p.frozen[:])))
}

@(private)
calendar_load_review :: proc(s: ^cal.Review_Store, g: ^rh.Calendar_Grant, subject: review.Subject) -> (cal.Review_Plan, bool) {
	id: review.ID
	confirmation: review.Digest
	if !cal.review_unhex(g.apply, id[:]) || !cal.review_unhex(g.confirm, confirmation[:]) {return {}, false}
	p, valid := cal.review_load(s, id)
	return p, valid && p.operation == g.operation && p.binding == subject.binding &&
	       p.preview == subject.preview && p.request == subject.request &&
	       cal.review_equal(p.confirmation, confirmation)
}

@(private)
calendar_workflow_bind :: proc(v: fp.Calendar_View, g: ^rh.Calendar_Grant, preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, false}
	defer delete(home)
	return calendar_bind_at(home, v, g, preview, fresh)
}

@(private)
calendar_bind_at :: proc(home: string, v: fp.Calendar_View, g: ^rh.Calendar_Grant, preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if !calendar_preview_shape(preview) || !rh.calendar_matches(g, v) {return {}, false}
	if _, valid := cal.saved_registry(v.selection); !valid {return {}, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	prepared, st := cal.prepare_saved(v.selection, v.account, a)
	if st != .Ok {return {}, false}
	// The root pin is the same Google credential root used by native Gmail.
	store, open := gmail_workflow_store_open(home)
	if !open {return {}, false}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	sum, inspected := saved_google_account_inspect(&store.credentials, v.account, gmail_workflow_now(nil))
	defer auth.summary_destroy(&sum)
	if inspected != .Ok || !calendar_summary_valid(v, sum) {return {}, false}
	subject := calendar_subject(v, preview, cal.saved_request_digest(&prepared), calendar_binding(v, &store, sum.login))
	if subject.family == .Invalid {return {}, false}
	id := calendar_service_identity(subject, nil)
	if spec.get(v.selection.id).effect != .Read {
		reviews: cal.Review_Store
		if !cal.review_open(store.app, false, &reviews) {return {}, false}
		defer if reviews.dir >= 0 {_ = cal.review_close(&reviews)}
		p, verified := calendar_load_review(&reviews, g, subject)
		if !verified {return {}, false}
		if fresh {
			now := gmail_workflow_now(nil)
			if !cal.review_current(&p, now) || !cal.review_unused(&reviews, &p) {
				_, _ = cal.review_status(&reviews, &p, now)
				return {}, false
			}
			storage: [spec.MAX_BODY]u8
			defer mem.zero_explicit(&storage, size_of(storage))
			if _, ok := cal.review_restore(&reviews, &p, &prepared, storage[:], a); !ok ||
			   !cal.review_current(&p, gmail_workflow_now(nil)) || !cal.review_unused(&reviews, &p) {return {}, false}
		} else if !cal.review_recovery_valid(&reviews, &p) {
			return {}, false
		}
		id = calendar_service_identity(subject, &p)
		if !cal.review_close(&reviews) {return {}, false}
	}
	live := gmail_workflow_store_live(&store, home)
	closed := gmail_workflow_store_close(&store)
	if !live || !closed {return {}, false}
	return id, true
}

@(private)
Calendar_Workflow :: struct {
	home: string,
	d: ^rh.Native_Dispatch,
	store: ^Gmail_Workflow_Store,
	reviews: ^cal.Review_Store,
	approval: ^cal.Review_Plan,
	request: ^cal.Prepared_Saved,
	view: fp.Calendar_View,
	google: ^google.Env,
	login: auth.Login,
	physical: review.Physical,
	claimed, denied, claim_uncertain: bool,
}

// Safe while auth holds its account lock. This does not enter host binding,
// inspect an account, or call a worker procedure recursively.
@(private)
calendar_workflow_active :: proc(ctx: rawptr) -> bool {
	w := (^Calendar_Workflow)(ctx)
	return !transport.cancelled(w.google.cancel) && time.tick_diff(time.tick_now(), w.google.deadline) > 0 &&
	       w.d.active(w.d.live_ctx)
}

@(private)
calendar_refresh_live :: proc(ctx: rawptr) -> bool {
	w := (^Calendar_Workflow)(ctx)
	return calendar_workflow_active(ctx) && gmail_workflow_store_live(w.store, w.home)
}

@(private)
calendar_workflow_acquire :: proc(ctx: rawptr, generation: u64) -> (auth.Lease, google.Status) {
	w := (^Calendar_Workflow)(ctx)
	if !calendar_refresh_live(ctx) || !w.d.live(w.d.live_ctx) {return {}, .Cancelled}
	req := google.acquisition(w.google, w.view.account, generation)
	req.bound = w.login
	req.allows_ctx = w
	req.allows = proc(ctx: rawptr, scopes: string) -> bool {
		w := (^Calendar_Workflow)(ctx)
		return cal.saved_scopes(w.view.selection, scopes) && calendar_refresh_live(ctx)
	}
	req.cancelled = proc(ctx: rawptr) -> bool {
		env := (^google.Env)(ctx)
		return !calendar_workflow_active(env.ctx)
	}
	left := time.tick_diff(time.tick_now(), w.google.deadline)
	if left <= 0 {return {}, .Cancelled}
	req.wait = i64(min(left, 30*time.Second))
	lease, seen, st := auth.acquire_with_summary(&w.store.credentials, req)
	defer auth.summary_destroy(&seen)
	if st != .Ok || !calendar_summary_valid(w.view, seen) || seen.login != w.login ||
	   seen.generation != lease.generation || seen.expires_at != lease.expires_at {
		auth.lease_destroy(&lease)
		#partial switch st {
		case .Cancelled: return {}, .Cancelled
		case .Busy: return {}, .Busy
		case .Memory: return {}, .Memory
		case .Refresh_Failed: return {}, .Network
		}
		return {}, .Replaced
	}
	return lease, .Ok
}

@(private)
calendar_workflow_live :: proc(ctx: rawptr, lease: ^auth.Lease) -> bool {
	w := (^Calendar_Workflow)(ctx)
	now := gmail_workflow_now(nil)
	if !calendar_refresh_live(ctx) || !w.d.live(w.d.live_ctx) || lease == nil || lease.login != w.login ||
	   now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	sum, st := auth.inspect(&w.store.credentials, google.SERVICE, w.view.account)
	defer auth.summary_destroy(&sum)
	if st != .Ok || !calendar_summary_valid(w.view, sum) || sum.login != lease.login ||
	   sum.generation != lease.generation || sum.expires_at != lease.expires_at {return false}
	if w.claimed && !cal.review_dispatch_matches(w.reviews, w.approval, w.physical) {return false}
	return calendar_refresh_live(ctx)
}

@(private)
calendar_workflow_claim :: proc(ctx: rawptr) -> bool {
	w := (^Calendar_Workflow)(ctx)
	now := gmail_workflow_now(nil)
	if !calendar_refresh_live(ctx) || !w.d.live(w.d.live_ctx) {return false}
	if !cal.review_current(w.approval, now) || !cal.review_unused(w.reviews, w.approval) {
		w.denied = true
		return false
	}
	w.claimed = cal.review_consume(w.reviews, w.approval, w.physical, w.request, now)
	w.claim_uncertain = !w.claimed && cal.review_dispatch_matches(w.reviews, w.approval, w.physical)
	w.denied = !w.claimed && !w.claim_uncertain
	return w.claimed
}

@(private)
Workflow_Client_Open :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code

@(private)
workflow_client_open :: proc(_: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	return transport.client_open(client, {hosts = hosts}, allocator)
}

@(private)
calendar_workflow_run :: proc(d: ^rh.Native_Dispatch, dst: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return 0, .Refused}
	defer delete(home)
	return calendar_dispatch_at(home, d, dst, a, workflow_client_open, nil)
}

// The dispatcher owns both stationary clients and chooses their hosts and allocator.
// The synchronous opener may borrow configuration that lives through both closes.
@(private)
calendar_dispatch_at :: proc(home: string, d: ^rh.Native_Dispatch, dst: []u8, a: mem.Allocator,
                             open_client: Workflow_Client_Open, open_ctx: rawptr) -> (int, rh.Native_Result) {
	if !rh.native_service_dispatch_valid(d) || d.op != .Calendar || len(dst) == 0 {return 0, .Refused}
	v := d.view.(fp.Calendar_View)
	g := &d.grant.service.(rh.Calendar_Grant)
	if !d.active(d.live_ctx) {return 0, .Stopped}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	prepared, st := cal.prepare_saved(v.selection, v.account, scratch)
	if st != .Ok {return 0, .Refused}
	family, valid := cal.saved_registry(v.selection)
	oauth, oauth_ok := registry.find(google.SERVICE)
	if !valid || !oauth_ok {return 0, .Refused}
	store, open := gmail_workflow_store_open(home)
	if !open {return 0, .Refused}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	summary, checked := saved_google_account_inspect(&store.credentials, v.account, gmail_workflow_now(nil))
	defer auth.summary_destroy(&summary)
	if checked != .Ok || !calendar_summary_valid(v, summary) {return 0, .Refused}
	subject := calendar_subject(v, d.connector.preview, cal.saved_request_digest(&prepared),
		calendar_binding(v, &store, summary.login))
	if subject.family == .Invalid {return 0, .Refused}
	change := spec.get(v.selection.id).effect != .Read
	reviews := cal.Review_Store{app = -1, dir = -1}
	defer if reviews.dir >= 0 {_ = cal.review_close(&reviews)}
	p: cal.Review_Plan
	data: [spec.MAX_BODY]u8
	defer mem.zero_explicit(&data, size_of(data))
	service := calendar_service_identity(subject, nil)
	if change {
		if !cal.review_open(store.app, false, &reviews) {return 0, .Refused}
		p, valid = calendar_load_review(&reviews, g, subject)
		if !valid || !cal.review_current(&p, gmail_workflow_now(nil)) || !cal.review_unused(&reviews, &p) {return 0, .Refused}
		service = calendar_service_identity(subject, &p)
		prepared, valid = cal.review_restore(&reviews, &p, &prepared, data[:], scratch)
		if !valid {return 0, .Refused}
	}
	// Acquisition takes this very login under lock. A subsequent same-alias
	// sign-in cannot turn the previously sampled binding into another lease.
	if service != d.service_binding || !gmail_workflow_store_live(&store, home) {return 0, .Refused}
	if !d.live(d.live_ctx) {return 0, .Stopped}

	limit := 120*time.Second if change else 30*time.Second
	local := time.tick_add(d.started, limit)
	deadline := d.deadline if time.tick_diff(d.deadline, local) > 0 else local
	if time.tick_diff(time.tick_now(), deadline) <= 0 {return 0, .Stopped}
	oauth_client, api: transport.Client
	defer transport.client_close(&oauth_client)
	defer transport.client_close(&api)
	if open_client == nil ||
	   open_client(open_ctx, &oauth_client, oauth.hosts, context.allocator) != .None ||
	   open_client(open_ctx, &api, family.hosts, context.allocator) != .None {return 0, .Failed}
	sign_in := google.Env{store = &store.credentials, client = &oauth_client, now = gmail_workflow_now,
		cancel = (^transport.Cancel)(d.cancel), deadline = deadline, refresh_exact_scope_set = true}
	t := d.connector.ticket
	physical := review.Physical{policy = review.Digest(d.connector.policy), device = u64be(d.connector.device),
		inode = u64be(d.connector.inode), run = u64be(t.run_id), step = u32be(t.step),
		serial = u32be(t.serial), wave = u32be(t.wave), item = u32be(t.item)}
	// lifetime: these thread-confined owners outlive the synchronous transport.
	work := Calendar_Workflow{home = home, d = d, store = &store, reviews = &reviews, approval = &p,
		request = &prepared, view = v, google = &sign_in, login = summary.login, physical = physical}
	sign_in.admission = {&work, calendar_refresh_live}
	sign_in.ctx = &work
	env := cal.Env{google_env = &sign_in, client = &api}
	guard := cal.Saved_Guard{ctx = &work, deadline = deadline, active = calendar_workflow_active,
		acquire = calendar_workflow_acquire, live = calendar_workflow_live}
	if change {
		guard.claim = {&work, calendar_workflow_claim}
		guard.may_send = {&work, proc(ctx: rawptr) -> bool {
			w := (^Calendar_Workflow)(ctx)
			if cal.review_current(w.approval, gmail_workflow_now(nil)) {return true}
			if !w.claimed {w.denied = true}
			return false
		}}
	}
	out: [dynamic]u8
	defer {
		mem.zero_explicit(raw_data(out), cap(out))
		delete(out)
	}
	result := cal.execute_saved(&env, &prepared, &guard, scratch, &out)
	output_ok := result.status == .Ok && len(out) <= len(dst) && fr.result_valid(.Plugin, 0, out[:])
	if work.claim_uncertain {return 0, .Lost}
	if work.denied {return 0, .Refused}
	if work.claimed {
		receipt := review.Receipt{state = .Not_Sent}
		switch {
		case output_ok:
			receipt = cal.saved_receipt(&prepared, out[:], scratch)
		case result.status == .Ok || result.status == .Applied_Unread:
			receipt = {state = .Accepted_Unread, count = 1}
		case result.status == .Outcome_Unknown:
			receipt.state = .Unknown
		case result.http >= 300:
			receipt.state = .Rejected
		}
		if !cal.review_finish(&reviews, &p, physical, receipt) ||
		   receipt.state == .Applied && !cal.review_result_matches(&reviews, &p, physical, out[:]) ||
		   !cal.review_close(&reviews) {return 0, .Lost}
		if receipt.state == .Unknown || receipt.state == .Accepted_Unread {return 0, .Lost}
	}
	root_live := gmail_workflow_store_live(&store, home)
	root_closed := gmail_workflow_store_close(&store)
	if output_ok && root_live && root_closed && calendar_workflow_active(&work) && d.live(d.live_ctx) {
		return copy(dst, out[:]), .Ok
	}
	if result.status == .Ok && change {return 0, .Lost}
	if result.status == .Cancelled {return 0, .Stopped}
	if !result.admitted {return 0, .Refused}
	return 0, .Failed
}
