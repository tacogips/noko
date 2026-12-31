#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import google "../../connectors/google"
import office "../../connectors/googledocs"
import spec "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
Sheets_Account :: struct {
	store: Gmail_Workflow_Store,
	home, account, scope: string,
	need: google.Need,
	seal: review.Digest,
}

@(private)
sheets_route :: proc(operation: spec.ID) -> (google.Need, string, bool) {
	row := spec.identity(operation)
	if row.product != .Sheets {return {}, "", false}
	need := google.Need{.Sheets, .Writer if row.role == .Writer else .Reader}
	scopes, defined := google.scopes_for(need)
	family, registered := registry.find("googledocs")
	if !defined || len(scopes) != 1 || !registered ||
	   family.credential_header != "Authorization" || family.credential_prefix != "Bearer " {return {}, "", false}
	host_count, credential_count := 0, 0
	for host in family.hosts {if host == spec.SHEETS_HOST {host_count += 1}}
	for host in family.credential_hosts {if host == spec.SHEETS_HOST {credential_count += 1}}
	if host_count != 1 || credential_count != 1 {return {}, "", false}
	count := 0
	for entry in family.operations {
		if entry.id != row.suffix {continue}
		want := registry.Effect.Write if row.effect == .Change else .Read
		if entry.scope != scopes[0] || entry.effect != want {return {}, "", false}
		count += 1
	}
	return need, scopes[0], count == 1
}

@(private)
sheets_hash_bytes :: proc(h: ^sha2.Context_256, bytes: []u8) {
	n := u64be(len(bytes))
	sha2.update(h, (cast(^[8]u8)&n)[:])
	sha2.update(h, bytes)
}

@(private)
sheets_hash_text :: proc(h: ^sha2.Context_256, s: string) {
	sheets_hash_bytes(h, transmute([]u8)s)
}

@(private)
sheets_hash_numbers :: proc(h: ^sha2.Context_256, numbers: []u64) {
	for number in numbers {
		encoded := u64be(number)
		sheets_hash_bytes(h, (cast(^[8]u8)&encoded)[:])
	}
}

@(private)
sheets_hash_finish :: proc(h: ^sha2.Context_256) -> review.Digest {
	digest: review.Digest
	sha2.final(h, digest[:])
	return digest
}

@(private)
sheets_now :: proc(_: rawptr) -> i64 {
	return time.time_to_unix(time.now())
}

@(private)
sheets_summary_valid :: proc(summary: auth.Summary, scope: string) -> bool {
	now := sheets_now(nil)
	return now > 0 && now < max(i64) - auth.EXPIRY_MARGIN &&
	       summary.state == .Active && summary.login != {} && summary.generation != 0 &&
	       summary.subject == "" && summary.policy == "" && summary.scopes == scope && summary.expires_at > 0
}

// Opens the same private roots as saved Gmail. Only the directory lifetime
// helper is shared here. Sheets verifies its own exact scope, role and host.
@(private)
sheets_account_open :: proc(home, account: string, id: spec.ID) -> (Sheets_Account, bool) {
	need, scope, registered := sheets_route(id)
	if !registered || !spec.sheets_account(account) {return {}, false}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, false}
	published := false
	defer if !published {_ = gmail_workflow_store_close(&store)}
	summary, checked := saved_google_account_inspect(&store.credentials, account, sheets_now(nil))
	defer auth.summary_destroy(&summary)
	if checked != .Ok || !sheets_summary_valid(summary, scope) || !gmail_workflow_store_live(&store, home) {return {}, false}
	store.binding.login = ([16]u8)(summary.login)
	b := store.binding
	row := spec.identity(id)
	h: sha2.Context_256
	sha2.init_256(&h)
	for name in ([?]string{"noko-native-sheets-account-1", rh.NATIVE_CATALOG_OWNER, google.SERVICE,
	                     account, summary.subject, scope, spec.SHEETS_HOST, row.qualified}) {sheets_hash_text(&h, name)}
	sheets_hash_numbers(&h, {u64(posix.geteuid()), spec.VERSION, u64(row.role), u64(row.effect),
	                       b.app_device, b.app_inode, b.credential_device, b.credential_inode,
	                       b.google_device, b.google_inode})
	sheets_hash_bytes(&h, b.login[:])
	seal := sheets_hash_finish(&h)
	if seal == {} {return {}, false}
	published = true
	return {store, home, account, scope, need, seal}, true
}

@(private)
sheets_account_live :: proc(a: ^Sheets_Account, lease: ^auth.Lease = nil) -> bool {
	if !gmail_workflow_store_live(&a.store, a.home) {return false}
	summary, checked := saved_google_account_inspect(&a.store.credentials, a.account, sheets_now(nil))
	defer auth.summary_destroy(&summary)
	if checked != .Ok || !sheets_summary_valid(summary, a.scope) ||
	   ([16]u8)(summary.login) != a.store.binding.login {return false}
	if lease != nil {
		now := sheets_now(nil)
		if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || lease.access == nil ||
		   lease.login != summary.login || lease.generation != summary.generation ||
		   lease.expires_at != summary.expires_at || lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	}
	return gmail_workflow_store_live(&a.store, a.home)
}

@(private)
sheets_preview_valid :: proc(p: rh.Native_Connector_Preview) -> bool {
	return rh.catalog_coord_valid(p.snapshot) && rh.catalog_id_valid(p.step) && p.source != {} && p.instance != {}
}

@(private)
sheets_preview_seal :: proc(preview: rh.Native_Connector_Preview) -> review.Digest {
	p := preview
	h: sha2.Context_256
	sha2.init_256(&h)
	sheets_hash_text(&h, "noko-native-sheets-preview-1")
	sheets_hash_bytes(&h, p.snapshot.authority[:])
	sheets_hash_text(&h, p.snapshot.id)
	sheets_hash_numbers(&h, {u64(p.snapshot.sequence)})
	sheets_hash_bytes(&h, p.source[:])
	sheets_hash_bytes(&h, p.instance[:])
	sheets_hash_text(&h, p.step)
	return sheets_hash_finish(&h)
}

@(private)
sheets_subject :: proc(a: ^Sheets_Account, v: fp.Sheets_View, read_path: string,
                         p: rh.Native_Connector_Preview, request: office.Saved_Request) -> (review.Subject, bool) {
	id := spec.identity(v.operation)
	if !office.sheets_saved_request_valid(v.operation, request) || request.need != a.need ||
	   request.account != a.account || v.account != a.account || read_path != v.options[.Input_File] ||
	   (request.input.file.inode != 0) != (read_path != "") ||
	   (request.input.parent.inode != 0) != (read_path != "") {return {}, false}
	mode, checked := office.sheets_saved_value_input(v.operation, request.body, v.options[.Value_Input])
	if !checked {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	for value in ([?]string{"noko-native-sheets-request-1", request.host, request.url, read_path,
	                      v.input_sha256, mode}) {sheets_hash_text(&h, value)}
	sheets_hash_numbers(&h, {u64(request.method), u64(read_path != ""), u64(len(request.headers))})
	for header in request.headers {
		sheets_hash_text(&h, header.name)
		sheets_hash_text(&h, header.value)
	}
	for i in ([?]office.File_Identity{request.input.file, request.input.parent}) {
		sheets_hash_numbers(&h, {i.device, i.inode, i.owner})
	}
	sheets_hash_bytes(&h, request.body)
	sheets_hash_bytes(&h, request.upload)
	return {.Sheets, id.qualified, a.seal, a.seal, sheets_preview_seal(p), sheets_hash_finish(&h)}, true
}

@(private)
sheets_slot_seal :: proc(s: review.Subject, g: ^rh.Sheets_Grant, approval: review.Digest) -> ([32]u8, bool) {
	if s.binding == {} || s.preview == {} || s.request == {} {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	for name in ([?]string{"noko-native-sheets-slot-1", s.operation, g.account, g.read_grant, g.apply, g.confirm}) {
		sheets_hash_text(&h, name)
	}
	sheets_hash_numbers(&h, {spec.VERSION, u64(g.operation), u64(g.has_read)})
	digests := [?]review.Digest{s.binding, s.preview, s.request, approval}
	for &digest in digests {sheets_hash_bytes(&h, digest[:])}
	sealed := ([32]u8)(sheets_hash_finish(&h))
	return sealed, sealed != {}
}

@(private)
Sheets_Guard :: struct {
	account: ^Sheets_Account,
	input: ^office.Saved_Input,
	dispatch: ^rh.Native_Dispatch,
	env: ^google.Env,
	reviews: ^review.Store,
	subject: review.Subject,
	approval: review.Approval,
	physical: review.Physical,
	claimed: review.Claim,
	claim_attempted, claim_won, lease_issued, receipt_durable: bool,
	capacity: int,
}

@(private)
sheets_guard_active :: proc(ctx: rawptr) -> bool {
	guard := (^Sheets_Guard)(ctx)
	d := guard.dispatch
	return d.active(d.live_ctx) && !transport.cancelled((^transport.Cancel)(d.cancel)) &&
	       time.tick_diff(time.tick_now(), guard.env.deadline) > 0
}

@(private)
sheets_guard_live :: proc(ctx: rawptr) -> bool {
	guard := (^Sheets_Guard)(ctx)
	return sheets_guard_active(ctx) && guard.dispatch.live(guard.dispatch.live_ctx) &&
	       sheets_account_live(guard.account) &&
	       sheets_review_live(guard) &&
	       (guard.input == nil || office.saved_input_live(guard.input, {ctx, sheets_guard_active})) && sheets_guard_active(ctx)
}

@(private)
sheets_review_live :: proc(guard: ^Sheets_Guard) -> bool {
	if guard.reviews == nil {return true}
	now := sheets_now(nil)
	return review.linked(guard.reviews) && now >= guard.approval.issued && now < guard.approval.expires
}

// This callback is also used during auth refresh with the account record
// locked. It deals only with time, ticket, cancellation and directories.
@(private)
sheets_refresh_allowed :: proc(ctx: rawptr) -> bool {
	guard := (^Sheets_Guard)(ctx)
	return sheets_guard_active(ctx) && gmail_workflow_store_live(&guard.account.store, guard.account.home) &&
	       sheets_review_live(guard)
}

@(private)
sheets_lease_live :: proc(ctx: rawptr, lease: ^auth.Lease) -> bool {
	guard := (^Sheets_Guard)(ctx)
	return sheets_guard_live(ctx) && sheets_account_live(guard.account, lease) && sheets_guard_active(ctx)
}

@(private)
sheets_acquire :: proc(ctx: rawptr, account: string, need: google.Need, rejected: u64) -> (auth.Lease, google.Status) {
	guard := (^Sheets_Guard)(ctx)
	a := guard.account
	if a.account != account || need != a.need || !sheets_guard_live(ctx) {return {}, .Denied}
	// Sheets changes have one submission. The worker cannot renew a
	// mutation after the pre-effect fence has been consumed.
	if rejected != 0 && a.need.access == .Writer {return {}, .Denied}
	pick := google.acquisition(guard.env, account, rejected)
	pick.bound = auth.Login(a.store.binding.login)
	pick.allows_ctx = guard
	pick.allows = proc(ctx: rawptr, scopes: string) -> bool {
		g := (^Sheets_Guard)(ctx)
		return scopes == g.account.scope && sheets_refresh_allowed(ctx)
	}
	left := time.tick_diff(time.tick_now(), guard.env.deadline)
	if left <= 0 {return {}, .Cancelled}
	pick.wait = i64(left)
	lease, summary, checked := auth.acquire_with_summary(&a.store.credentials, pick)
	defer auth.summary_destroy(&summary)
	if checked != .Ok || !sheets_summary_valid(summary, a.scope) || !sheets_lease_live(ctx, &lease) {
		auth.lease_destroy(&lease)
		return {}, .Denied
	}
	guard.lease_issued = true
	return lease, .Ok
}

@(private)
sheets_home :: proc(a: mem.Allocator) -> (string, bool) {
	path, found := os.lookup_env_alloc("HOME", a)
	return path, found && path != ""
}
