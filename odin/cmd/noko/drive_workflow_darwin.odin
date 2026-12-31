#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import google "../../connectors/google"
import gd "../../connectors/googledocs"
import office "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fc "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
DRIVE_API_HOST :: "www.googleapis.com"
@(private)
DRIVE_OAUTH_HOST :: "oauth2.googleapis.com"

@(private)
drive_registry :: proc(id: office.ID) -> (google.Need, string, bool) {
	row := office.identity(id)
	if row.product != .Drive {return {}, "", false}
	need := google.Need{.Drive, .Writer if row.role == .Writer else .Reader}
	scopes, found := google.scopes_for(need)
	if !found || len(scopes) != 1 {return {}, "", false}
	family, registered := registry.find("googledocs")
	oauth, signed := registry.find(google.SERVICE)
	if !registered || !signed || family.credential_header != "Authorization" || family.credential_prefix != "Bearer " ||
	   len(oauth.hosts) != 1 || oauth.hosts[0] != DRIVE_OAUTH_HOST {return {}, "", false}
	api, upload: bool
	for host in family.credential_hosts {
		api = api || host == DRIVE_API_HOST
		upload = upload || host == gd.UPLOAD_HOST
	}
	if !api || !upload {return {}, "", false}
	effect := registry.Effect.Read if row.effect == .Read else registry.Effect.Write
	#partial switch id {
	case .Files_Delete, .Permissions_Delete, .Comments_Delete, .Replies_Delete: effect = .Delete
	}
	for op in family.operations {
		if op.id == row.suffix && op.scope == scopes[0] && op.effect == effect {return need, scopes[0], true}
	}
	return {}, "", false
}

@(private)
drive_now :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private)
drive_summary_ok :: proc(s: auth.Summary, scope: string) -> bool {
	return s.state == .Active && s.login != {} && s.generation != 0 && s.expires_at > 0 &&
	       s.subject == "" && s.policy == "" && scope != "" && s.scopes == scope
}

@(private)
drive_frame :: proc(h: ^sha2.Context_256, value: []u8) {
	n := u64be(len(value))
	sha2.update(h, mem.ptr_to_bytes(&n))
	sha2.update(h, value)
}

@(private)
drive_frame_text :: proc(h: ^sha2.Context_256, value: string) {
	drive_frame(h, transmute([]u8)value)
}

@(private)
drive_frame_number :: proc(h: ^sha2.Context_256, value: u64) {
	n := u64be(value)
	sha2.update(h, mem.ptr_to_bytes(&n))
}

@(private)
drive_finish_hash :: proc(h: ^sha2.Context_256) -> review.Digest {
	digest: review.Digest
	sha2.final(h, digest[:])
	return digest
}

@(private)
drive_frame_file :: proc(h: ^sha2.Context_256, id: gd.File_Identity) {
	for n in ([3]u64{id.device, id.inode, id.owner}) {drive_frame_number(h, n)}
}

@(private)
drive_authority :: proc(store: ^Gmail_Workflow_Store, id: office.ID, account, scope: string) -> review.Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	for part in ([6]string{"noko-drive-authority-1", rh.NATIVE_CATALOG_OWNER, office.identity(id).qualified,
	                      account, scope, DRIVE_API_HOST}) {
		drive_frame_text(&h, part)
	}
	drive_frame_number(&h, u64(posix.geteuid()))
	drive_frame_number(&h, office.VERSION)
	drive_frame_number(&h, u64(office.identity(id).role))
	b := store.binding
	for n in ([6]u64{b.app_device, b.app_inode, b.credential_device, b.credential_inode, b.google_device, b.google_inode}) {
		drive_frame_number(&h, n)
	}
	drive_frame(&h, b.login[:])
	return drive_finish_hash(&h)
}

@(private)
drive_preview_digest :: proc(preview: ^rh.Native_Connector_Preview) -> review.Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	drive_frame_text(&h, "noko-drive-preview-1")
	drive_frame(&h, preview.snapshot.authority[:])
	drive_frame_text(&h, preview.snapshot.id)
	drive_frame_number(&h, u64(preview.snapshot.sequence))
	drive_frame(&h, preview.source[:])
	drive_frame(&h, preview.instance[:])
	drive_frame_text(&h, preview.step)
	return drive_finish_hash(&h)
}

@(private)
drive_request_digest :: proc(p: ^gd.Prepared, grant: rh.Drive_Grant) -> review.Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	drive_frame_text(&h, "noko-drive-request-1")
	scratch: [80]u8
	headers: [4]http.Field
	wire, built := gd.saved_request(p, &headers, &scratch)
	if !built {return {}}
	drive_frame_text(&h, wire.host)
	drive_frame_text(&h, wire.url)
	drive_frame_number(&h, u64(wire.method))
	drive_frame_number(&h, u64(len(wire.headers)))
	for header in wire.headers {
		drive_frame_text(&h, header.name)
		drive_frame_text(&h, header.value)
	}
	drive_frame_number(&h, p.request.max_bytes)
	drive_frame_number(&h, u64(p.request.max_pages))
	for value, opt in p.request.values {
		drive_frame_number(&h, u64(opt in p.request.seen))
		drive_frame_text(&h, value)
	}
	for bytes in ([2][]u8{p.body, p.upload}) {
		drive_frame_number(&h, u64(len(bytes)))
		digest := drive_hash(bytes)
		drive_frame(&h, digest[:])
	}
	drive_frame_file(&h, p.input.file)
	drive_frame_file(&h, p.input.parent)
	drive_frame_file(&h, p.sink.parent)
	for part in ([3]string{grant.read_grant, grant.create_grant, grant.overwrite_grant}) {drive_frame_text(&h, part)}
	for bit in ([3]bool{grant.has_read, grant.has_create, grant.has_overwrite}) {drive_frame_number(&h, u64(bit))}
	return drive_finish_hash(&h)
}

@(private)
drive_decode_hex :: proc(s: string, out: []u8) -> bool {
	if len(s) != 2 * len(out) {return false}
	for i in 0..<len(s) {
		c := s[i]
		digit: u8
		switch c {
		case '0'..='9': digit = c - '0'
		case 'a'..='f': digit = c - 'a' + 10
		case: return false
		}
		out[i/2] = out[i/2] << 4 | digit
	}
	return true
}

@(private)
Drive_Work :: struct {
	dispatch: ^rh.Native_Dispatch,
	home, account, scope: string,
	store: Gmail_Workflow_Store,
	need: google.Need,
	oauth: google.Env,
	prepared: gd.Prepared,
	input: gd.Saved_Input,
	sink: gd.Saved_Sink,
	published: bool,
	subject: review.Subject,
	approval: review.Approval,
	reviews: review.Store,
	claim: review.Claim,
	review_open, claim_attempted, claimed, receipt_durable: bool,
	deadline: time.Tick,
	capacity: int,
}

@(private)
drive_work_active :: proc(ctx: rawptr) -> bool {
	w := (^Drive_Work)(ctx)
	if w.dispatch == nil {return true}
	d := w.dispatch
	return d.active(d.live_ctx) && !transport.cancelled((^transport.Cancel)(d.cancel)) &&
	       time.tick_diff(time.tick_now(), w.deadline) > 0
}

@(private)
drive_work_linked :: proc(ctx: rawptr) -> bool {
	w := (^Drive_Work)(ctx)
	return drive_work_active(w) && gmail_workflow_store_live(&w.store, w.home) &&
	       (!w.input.open || gd.saved_input_live(&w.input, {ctx, drive_work_active}))
}

@(private)
drive_work_live :: proc(ctx: rawptr) -> bool {
	w := (^Drive_Work)(ctx)
	return drive_refresh_live(ctx) && (w.dispatch == nil || w.dispatch.live(w.dispatch.live_ctx)) && drive_work_active(w)
}

@(private)
drive_refresh_live :: proc(ctx: rawptr) -> bool {
	w := (^Drive_Work)(ctx)
	if !drive_work_linked(w) {return false}
	if !w.review_open {return true}
	if !review.linked(&w.reviews) {return false}
	if w.approval.id == {} {return w.sink.open}
	now := drive_now(nil)
	return now >= w.approval.issued && now < w.approval.expires
}

@(private)
drive_take_lease :: proc(ctx: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status) {
	w := (^Drive_Work)(ctx)
	if account != w.account || need != w.need ||
	   rejected != 0 && need.access == .Writer || !drive_work_live(w) {return {}, .Replaced}
	pick := google.acquisition(&w.oauth, account, rejected)
	pick.bound = auth.Login(w.store.binding.login)
	pick.allows_ctx = w
	pick.allows = proc(ctx: rawptr, scopes: string) -> bool {
		return scopes == (^Drive_Work)(ctx).scope && drive_refresh_live(ctx)
	}
	pick.cancelled = proc(ctx: rawptr) -> bool {
		return !drive_work_active((^google.Env)(ctx).ctx)
	}
	left := time.tick_diff(time.tick_now(), w.oauth.deadline)
	if left <= 0 {return {}, .Cancelled}
	pick.wait = i64(min(left, 30 * time.Second))
	lease, summary, status := auth.acquire_with_summary(&w.store.credentials, pick)
	defer auth.summary_destroy(&summary)
	if status == .Ok && drive_summary_ok(summary, w.scope) && drive_lease_live(w, &lease) {return lease, .Ok}
	auth.lease_destroy(&lease)
	if status == .Cancelled {return {}, .Cancelled}
	if status == .Memory {return {}, .Memory}
	return {}, .Replaced
}

@(private)
drive_lease_live :: proc(ctx: rawptr, lease: ^auth.Lease) -> bool {
	w := (^Drive_Work)(ctx)
	if lease == nil || lease.access == nil || lease.login != auth.Login(w.store.binding.login) || !drive_work_live(w) {return false}
	now := drive_now(nil)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	summary, st := auth.inspect(&w.store.credentials, google.SERVICE, w.account, include_policy = true)
	defer auth.summary_destroy(&summary)
	return st == .Ok && drive_summary_ok(summary, w.scope) && summary.login == lease.login &&
	       summary.generation == lease.generation && summary.expires_at == lease.expires_at && drive_work_linked(w)
}

@(private)
drive_prepare_work :: proc(w: ^Drive_Work, view: ^fp.Drive_View, grant: rh.Drive_Grant,
                           preview: rh.Native_Connector_Preview, check_target: bool, a: mem.Allocator) -> bool {
	if !rh.drive_rights_match(grant, view^) || !rh.catalog_coord_valid(preview.snapshot) ||
	   !rh.catalog_id_valid(preview.step) || preview.source == {} || preview.instance == {} || !drive_work_active(w) {return false}
	need, scope, registered := drive_registry(view.operation)
	if !registered {return false}
	w.need, w.scope, w.account = need, scope, view.account
	selection := fp.drive_selection(view)
	inputs: gd.Inputs
	live := transport.Live_Admission{w, drive_work_linked}
	r, valid := gd.drive_saved_request(selection)
	if !valid {return false}
	store, store_opened := gmail_workflow_store_open(w.home)
	if !store_opened {return false}
	w.store = store
	summary, st := saved_google_account_inspect(&w.store.credentials, view.account, drive_now(nil))
	defer auth.summary_destroy(&summary)
	if st != .Ok || !drive_summary_ok(summary, scope) || !drive_work_linked(w) {return false}
	w.store.binding.login = ([16]u8)(summary.login)
	if check_target && grant.has_read {
		handle, status := gd.saved_input_open(r.values[.Input], grant.read_grant,
		                                      view.input_sha256, r.max_bytes, live, a)
		if status != .Ok {return false}
		w.input = handle
		inputs = office_input_view(&w.input)
	}
	if grant.has_create {
		path := r.values[.Output]
		if check_target {
			sink, status := gd.saved_sink_open(path, grant.create_grant, grant.overwrite_grant, grant.has_overwrite, live)
			if status != .Ok {return false}
			w.sink = sink
			inputs.sink = gd.saved_sink_description(&w.sink)
		} else {
			parent, found := gd.saved_sink_parent(path, grant.create_grant, live)
			if !found {return false}
			inputs.sink = {path = path, parent = parent, replace = grant.has_overwrite}
		}
	}
	// Read comparison binds the source and parent but does not inspect the
	// output leaf. A completed read must reopen after publishing that leaf.
	if check_target {
		prepared, status := gd.prepare_saved(selection, inputs, a)
		if status != .Ok {return false}
		w.prepared = prepared
		if w.prepared.request != r || w.prepared.operation != view.operation {return false}
	}
	if !drive_work_linked(w) {return false}
	pinned := preview
	digest := drive_read_digest(preview, inputs.sink, grant)
	if check_target && office.identity(view.operation).effect == .Change {
		digest = drive_request_digest(&w.prepared, grant)
		if digest == {} {return false}
	}
	binding := drive_authority(&w.store, view.operation, view.account, scope)
	w.subject = {
		family = .Drive, operation = office.identity(view.operation).qualified,
		principal = binding, binding = binding, preview = drive_preview_digest(&pinned),
		request = digest,
	}
	return true
}

@(private)
drive_work_close :: proc(w: ^Drive_Work) -> bool {
	gd.prepared_destroy(&w.prepared)
	input_closed := gd.saved_input_close(&w.input)
	sink_closed := gd.saved_sink_close(&w.sink)
	review_closed := !w.review_open || review.close(&w.reviews)
	w.review_open = false
	return gmail_workflow_store_close(&w.store) && input_closed && sink_closed && review_closed
}

@(private)
drive_binding :: proc(w: ^Drive_Work, grant: rh.Drive_Grant, fresh: bool) -> ([32]u8, bool) {
	id: review.ID
	confirmation: review.Digest
	approval: review.Approval
	if office.identity(grant.operation).effect == .Change {
		if !drive_decode_hex(grant.apply, id[:]) || !drive_decode_hex(grant.confirm, confirmation[:]) {return {}, false}
		found: bool
		reviews, opened := review.open_at(w.store.app, false)
		if !opened {return {}, false}
		w.reviews, w.review_open = reviews, true
		approval, found = office_review_inspect(&w.reviews, id, confirmation, &w.subject, fresh, drive_now(nil))
		if !found {return {}, false}
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	drive_frame_text(&h, "noko-drive-service-binding-1")
	drive_frame(&h, w.subject.binding[:])
	drive_frame(&h, w.subject.preview[:])
	drive_frame(&h, w.subject.request[:])
	drive_frame(&h, approval.commitment[:])
	w.approval = approval
	return ([32]u8)(drive_finish_hash(&h)), true
}

@(private)
drive_workflow_bind :: proc(view: fp.Drive_View, grant: ^rh.Drive_Grant, preview: rh.Native_Connector_Preview,
                            fresh: bool) -> ([32]u8, bool) {
	if grant == nil {return {}, false}
	typed: rh.Service_Grant = grant^
	if !rh.native_service_grant_matches(&typed, .Drive, view) {return {}, false}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, false}
	defer delete(home)
	w := Drive_Work{home = home}
	scoped := view
	if !drive_prepare_work(&w, &scoped, grant^, preview, fresh, context.allocator) {
		_ = drive_work_close(&w)
		return {}, false
	}
	binding, valid := drive_binding(&w, grant^, fresh)
	linked := drive_account_live(&w.store, w.home, w.account, w.scope)
	closed := drive_work_close(&w)
	if !valid || !linked || !closed {return {}, false}
	return binding, true
}

@(private)
drive_claim :: proc(ctx: rawptr, prepared: ^gd.Prepared) -> bool {
	w := (^Drive_Work)(ctx)
	if prepared != &w.prepared || !w.review_open || w.claim_attempted || w.dispatch == nil ||
	   !drive_work_live(w) {return false}
	w.claim_attempted = true
	physical := office_review_physical(w.dispatch.connector)
	frozen := review.Frozen{prepared.body, prepared.upload}
	claim, ok := review.consume(&w.reviews, w.approval.id, w.approval.confirmation, w.subject, physical,
	                            frozen, {ctx, drive_now, drive_work_live})
	if !ok {return false}
	w.claim, w.claimed = claim, true
	return true
}

@(private)
drive_claimed_live :: proc(ctx: rawptr) -> bool {
	w := (^Drive_Work)(ctx)
	return w.claimed && review.dispatch_matches(&w.reviews, w.subject, w.claim,
	                                            office_review_physical(w.dispatch.connector))
}

@(private)
drive_finish :: proc(ctx: rawptr, outcome: gd.Outcome, bytes: []u8) -> bool {
	w := (^Drive_Work)(ctx)
	receipt := office_review_receipt(outcome, bytes, w.capacity)
	if receipt.state == .Applied {
		receipt.count = 1
		receipt.id = gd.drive_receipt_id(bytes)
	}
	w.receipt_durable = review.finish(&w.reviews, w.subject, w.claim, receipt)
	return w.receipt_durable
}

@(private)
drive_account_live :: proc(store: ^Gmail_Workflow_Store, home, account, scope: string) -> bool {
	summary, status := saved_google_account_inspect(&store.credentials, account, drive_now(nil))
	defer auth.summary_destroy(&summary)
	return status == .Ok && drive_summary_ok(summary, scope) && summary.login == auth.Login(store.binding.login) &&
	       gmail_workflow_store_live(store, home)
}

@(private)
drive_workflow_run :: proc(d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	return drive_workflow_run_clients(d, out, a, nil, drive_open_clients)
}

@(private, rodata)
drive_token_hosts := [1]string{DRIVE_OAUTH_HOST}
@(private, rodata)
drive_api_hosts := [2]string{DRIVE_API_HOST, gd.UPLOAD_HOST}

@(private)
drive_open_clients :: proc(_: rawptr, tokens, api: ^transport.Client) -> bool {
	return transport.client_open(tokens, {hosts = drive_token_hosts[:]}) == .None &&
	       transport.client_open(api, {hosts = drive_api_hosts[:]}) == .None
}

@(private)
drive_workflow_run_clients :: proc(d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator,
                                   ctx: rawptr, open: proc(rawptr, ^transport.Client, ^transport.Client) -> bool) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(d) || d.op != .Drive {return 0, .Refused}
	view, typed := d.view.(fp.Drive_View)
	grant, granted := d.grant.service.(rh.Drive_Grant)
	if !typed || !granted {return 0, .Refused}
	if !d.active(d.live_ctx) {return 0, .Stopped}
	home, present := os.lookup_env_alloc("HOME", a)
	if !present {return 0, .Refused}
	defer delete(home, a)
	budget := 30 * time.Second
	if office.identity(view.operation).effect == .Change {budget = 120 * time.Second}
	#partial switch view.operation {
	case .Files_Download, .Files_Export, .Revisions_Download: budget = 120 * time.Second
	case .Files_Upload: budget = 300 * time.Second
	}
	cap := time.tick_add(d.started, budget)
	deadline := cap if time.tick_diff(cap, d.deadline) > 0 else d.deadline
	w := Drive_Work{dispatch = d, home = home, deadline = deadline, capacity = len(out)}
	defer if w.store.app_open || w.sink.open || w.prepared.allocator.procedure != nil {_ = drive_work_close(&w)}
	if !drive_prepare_work(&w, &view, grant, d.connector.preview, true, a) {
		return 0, .Refused if drive_work_active(&w) else .Stopped
	}
	binding, valid := drive_binding(&w, grant, true)
	if !valid || binding != d.service_binding || !drive_work_live(&w) {
		return 0, .Refused if drive_work_active(&w) else .Stopped
	}
	if grant.has_create {
		reviews, opened := review.open_at(w.store.app, true)
		if !opened {return 0, .Refused}
		w.reviews, w.review_open = reviews, true
		physical := office_review_physical(d.connector)
		if !review.sink_unused(&w.reviews, w.subject, physical) {return 0, .Refused}
	}
	oauth, api: transport.Client
	defer transport.client_close(&oauth)
	defer transport.client_close(&api)
	if open == nil || !drive_work_live(&w) || !open(ctx, &oauth, &api) {return 0, .Failed}
	w.oauth = {
		store = &w.store.credentials, client = &oauth, now = drive_now, ctx = &w, deadline = deadline,
		cancel = (^transport.Cancel)(d.cancel), exact_refresh_scope = w.scope, refresh_exact_scope_set = true,
		admission = {&w, drive_refresh_live},
	}
	env := gd.Env{google = &w.oauth, client = &api, cancel = w.oauth.cancel}
	guard := gd.Guard{
		ctx = &w, deadline = deadline, cancel = w.oauth.cancel, login = auth.Login(w.store.binding.login),
		active = drive_work_active, live = drive_work_live, acquire = drive_take_lease, lease_live = drive_lease_live,
		claim = drive_claim, claimed_live = drive_claimed_live, finish = drive_finish, sink_live = drive_sink_live, sink_commit = drive_sink_commit,
	}
	built, alloc_error := strings.builder_make_none(a)
	if alloc_error != nil {return 0, .Failed}
	defer {
		bytes := built.buf[:]
		if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
		strings.builder_destroy(&built)
	}
	outcome := gd.execute_saved(&env, &w.prepared, &guard, &built)
	data := transmute([]u8)strings.to_string(built)
	complete := outcome.status == .Ok && (!grant.has_create || w.published) &&
	            len(data) != 0 && len(data) <= len(out) && fc.result_valid(.Plugin, 0, data)
	change := office.identity(view.operation).effect == .Change
	if change && outcome.status == .Ok && !w.claimed {return 0, .Lost}
	if w.claimed && !w.receipt_durable {return 0, .Lost}
	if change && !w.claimed && w.claim_attempted {
		return 0, .Refused if drive_work_active(&w) else .Stopped
	}
	live := drive_work_live(&w)
	closed := drive_work_close(&w)
	if !live || !closed {
		if w.claimed || w.published {return 0, .Lost}
		return 0, .Stopped if !d.active(d.live_ctx) else .Failed
	}
	if !complete {
		if outcome.status == .Outcome_Unknown || w.published ||
		   w.claimed && (outcome.effect == .Accepted_Unread || outcome.effect == .Unknown || outcome.status == .Ok) {return 0, .Lost}
		if outcome.status == .Cancelled && !w.claimed {return 0, .Stopped}
		return 0, .Failed
	}
	return copy(out, data), .Ok
}

@(private)
drive_read_digest :: proc(preview: rh.Native_Connector_Preview, sink: gd.Sink, grant: rh.Drive_Grant) -> review.Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	drive_frame_text(&h, "noko-drive-read-1")
	source := preview.source
	drive_frame(&h, source[:])
	drive_frame_file(&h, sink.parent)
	drive_frame_text(&h, grant.create_grant)
	drive_frame_text(&h, grant.overwrite_grant)
	drive_frame_number(&h, u64(grant.has_create))
	drive_frame_number(&h, u64(grant.has_overwrite))
	return drive_finish_hash(&h)
}
