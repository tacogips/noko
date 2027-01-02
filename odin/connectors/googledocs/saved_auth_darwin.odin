package connector_googledocs

import "core:crypto/sha2"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import google "../google"
import files "../intentstore"
import review "../productivityreview"
import transport "../transport"
import spec "spec"

Account_Binding :: struct {
	app, credentials, google_dir: File_Identity,
	need: google.Need,
	login: auth.Login,
}

// The Darwin composer owns and revalidates app. This owner duplicates the
// credentials and Google directory handles and borrows account and callbacks.
Saved_Account :: struct {
	app, directory: posix.FD,
	store: auth.Store,
	binding: Account_Binding,
	account: string,
	root_live: transport.Live_Admission,
	open: bool,
}

@(private)
office_scope :: proc(need: google.Need) -> string {
	if need.service != .Docs && need.service != .Sheets && need.service != .Drive {return ""}
	scopes, ok := google.scopes_for(need)
	return scopes[0] if ok && len(scopes) == 1 else ""
}

@(private)
summary_matches :: proc(summary: auth.Summary, need: google.Need) -> bool {
	scope := office_scope(need)
	return scope != "" && summary.scopes == scope && summary.state == .Active &&
	       summary.login != {} && summary.generation != 0 && summary.expires_at > 0 &&
	       summary.subject == "" && summary.policy == ""
}

@(private)
directory_linked :: proc(parent, dir: posix.FD, leaf: cstring, identity: File_Identity) -> bool {
	named: posix.stat_t
	return identity.inode != 0 && files.private_directory(dir) && fd_identity(dir) == identity &&
	       posix.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       posix.S_ISDIR(named.st_mode) && file_identity(&named) == identity
}

// Only directory linkage, no recursive credential inspection. Safe for the
// acquisition policy while auth owns its record lock.
@(private)
account_roots_live :: proc(a: ^Saved_Account) -> bool {
	return a != nil && a.open && path_live(a.root_live) && files.private_directory(a.app) &&
	       fd_identity(a.app) == a.binding.app &&
	       directory_linked(a.app, posix.FD(a.store.dir), "credentials", a.binding.credentials) &&
	       directory_linked(posix.FD(a.store.dir), a.directory, google.SERVICE, a.binding.google_dir)
}

saved_account_open :: proc(app: posix.FD, account: string, need: google.Need, root_live: transport.Live_Admission) -> (Saved_Account, bool) {
	if !auth.valid_name(account) || office_scope(need) == "" || !path_live(root_live) ||
	   !files.private_directory(app) {return {}, false}
	credentials := posix.openat(app, "credentials", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if credentials < 0 {return {}, false}
	a := Saved_Account{
		app = app, directory = -1, store = {dir = i32(credentials), open = true},
		binding = {app = fd_identity(app), credentials = fd_identity(credentials), need = need},
		account = account, root_live = root_live, open = true,
	}
	published := false
	defer if !published {_ = saved_account_close(&a)}
	if !files.private_directory(credentials) {return {}, false}
	a.directory = posix.openat(credentials, google.SERVICE, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if a.directory < 0 {return {}, false}
	a.binding.google_dir = fd_identity(a.directory)
	if !account_roots_live(&a) {return {}, false}
	summary, st := auth.inspect(&a.store, google.SERVICE, account, include_policy = true)
	defer auth.summary_destroy(&summary)
	if st != .Ok || !summary_matches(summary, need) || !account_roots_live(&a) {return {}, false}
	a.binding.login = summary.login
	published = true
	return a, true
}

saved_account_close :: proc(a: ^Saved_Account) -> bool {
	if a == nil || !a.open {return true}
	google_closed := a.directory < 0 || posix.close(a.directory) == .OK
	store_closed := !a.store.open || posix.close(posix.FD(a.store.dir)) == .OK
	a^ = {}
	return google_closed && store_closed
}

saved_account_binding :: proc(a: ^Saved_Account) -> (Account_Binding, bool) {
	if !account_roots_live(a) {return {}, false}
	summary, st := auth.inspect(&a.store, google.SERVICE, a.account, include_policy = true)
	defer auth.summary_destroy(&summary)
	if st != .Ok || !summary_matches(summary, a.binding.need) || summary.login != a.binding.login ||
	   !account_roots_live(a) {return {}, false}
	return a.binding, true
}

Lease_Policy :: struct {
	ctx: rawptr,
	active, live: proc(ctx: rawptr) -> bool,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
	now: proc(ctx: rawptr) -> i64,
}

@(private)
Lease_Context :: struct {
	account: ^Saved_Account,
	policy: Lease_Policy,
	refresh: auth.Refresh_Proc,
}

@(private)
lease_active :: proc(policy: Lease_Policy) -> bool {
	return policy.active != nil && policy.live != nil && policy.now != nil &&
	       policy.deadline != {} && time.tick_diff(time.tick_now(), policy.deadline) > 0 &&
	       !transport.cancelled(policy.cancel) && policy.active(policy.ctx)
}

@(private)
refresh_allowed :: proc(ctx: rawptr) -> bool {
	state := (^Lease_Context)(ctx)
	return lease_active(state.policy) && account_roots_live(state.account)
}

// The caller owns the successful lease. OAuth is a fixed Google request
// using the host's client. Subject and exact scope are checked before
// acquisition and on the snapshot that supplied the token.
saved_account_lease :: proc(a: ^Saved_Account, oauth: ^transport.Client, policy: Lease_Policy,
                            rejected: u64) -> (auth.Lease, google.Status) {
	if !lease_active(policy) || !policy.live(policy.ctx) || oauth == nil {return {}, .Cancelled}
	binding, bound := saved_account_binding(a)
	if !bound {return {}, .Replaced}
	// lifetime: refresh and auth acquisition are synchronous and borrow state.
	state := Lease_Context{account = a, policy = policy}
	env := google.Env{
		store = &a.store, client = oauth, ctx = &state, deadline = policy.deadline, cancel = policy.cancel,
		now = proc(ctx: rawptr) -> i64 {
			p := (^Lease_Context)(ctx).policy
			return p.now(p.ctx)
		},
		admission = {&state, refresh_allowed},
		exact_refresh_scope = office_scope(binding.need),
		refresh_exact_scope_set = true,
	}
	left := time.tick_diff(time.tick_now(), policy.deadline)
	if left <= 0 {return {}, .Cancelled}
	request := google.acquisition(&env, a.account, rejected)
	state.refresh = request.refresh
	request.refresh = proc(ctx: rawptr, grant: ^auth.Grant, into: ^auth.Refreshed) -> auth.Refresh_Result {
		lease := (^Lease_Context)((^google.Env)(ctx).ctx)
		if grant.subject != "" || grant.policy != "" || !refresh_allowed(lease) {return .Failed}
		return lease.refresh(ctx, grant, into)
	}
	request.bound = binding.login
	request.wait = i64(min(left, 30 * time.Second))
	request.cancelled = proc(ctx: rawptr) -> bool {return !refresh_allowed((^google.Env)(ctx).ctx)}
	request.allows_ctx = &state
	request.allows = proc(ctx: rawptr, scope: string) -> bool {
		return scope == office_scope((^Lease_Context)(ctx).account.binding.need) && refresh_allowed(ctx)
	}
	lease, summary, st := auth.acquire_with_summary(&a.store, request)
	defer auth.summary_destroy(&summary)
	keep := false
	defer if !keep {auth.lease_destroy(&lease)}
	#partial switch st {
	case .Ok:
	case .Cancelled: return {}, .Cancelled
	case .Memory: return {}, .Memory
	case .Conflict: return {}, .Replaced
	case .Login_Required: return {}, .Sign_In_Again
	case .Busy: return {}, .Busy
	case .Revoked: return {}, .Revoked
	case: return {}, .Store_Failed
	}
	if !summary_matches(summary, binding.need) || summary.login != binding.login ||
	   lease.generation != summary.generation || lease.expires_at != summary.expires_at ||
	   !saved_account_lease_live(a, policy, &lease) {return {}, .Replaced}
	keep = true
	return lease, .Ok
}

saved_account_lease_live :: proc(a: ^Saved_Account, policy: Lease_Policy, lease: ^auth.Lease) -> bool {
	if lease == nil || lease.access == nil || !lease_active(policy) || !policy.live(policy.ctx) ||
	   !account_roots_live(a) || lease.login != a.binding.login {return false}
	now := policy.now(policy.ctx)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	summary, st := auth.inspect(&a.store, google.SERVICE, a.account, include_policy = true)
	defer auth.summary_destroy(&summary)
	return st == .Ok && summary_matches(summary, a.binding.need) && summary.login == lease.login &&
	       summary.generation == lease.generation && summary.expires_at == lease.expires_at &&
	       account_roots_live(a) && lease_active(policy)
}

// Status authentication uses the current exact account, role and linked
// directory identities. It does not require paths, body bytes or approval.
saved_principal :: proc(operation: spec.ID, a: ^Saved_Account) -> (review.Status_Subject, bool) {
	b, ok := saved_account_binding(a)
	row := spec.identity(operation)
	if !ok || row.product == .Invalid {return {}, false}
	family: review.Family
	need := google.Need{access = .Reader if row.role == .Reader else .Writer}
	switch row.product {
	case .Invalid: return {}, false
	case .Docs: family, need.service = .Docs, .Docs
	case .Sheets: family, need.service = .Sheets, .Sheets
	case .Drive: family, need.service = .Drive, .Drive
	}
	if need != b.need {return {}, false}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for field in ([]string{"noko/office/account/v1", a.account, row.qualified, office_scope(b.need)}) {
		request_frame(&hash, transmute([]u8)field)
	}
	identity_frame(&hash, b.app)
	identity_frame(&hash, b.credentials)
	identity_frame(&hash, b.google_dir)
	request_frame(&hash, b.login[:])
	principal: review.Digest
	sha2.final(&hash, principal[:])
	return {family, row.qualified, principal}, true
}

saved_rights_binding :: proc(principal, rights: review.Digest) -> review.Digest {
	if principal == {} || rights == {} {return {}}
	local_principal, local_rights := principal, rights
	hash: sha2.Context_256
	sha2.init_256(&hash)
	request_frame(&hash, transmute([]u8)string("noko/office/rights/v1"))
	request_frame(&hash, local_principal[:])
	request_frame(&hash, local_rights[:])
	binding: review.Digest
	sha2.final(&hash, binding[:])
	return binding
}

// Bind typed request, account and storage identity, exact granted rights and
// the actual catalog preview. The two digest arguments are host-framed.
saved_subject :: proc(p: ^Prepared, a: ^Saved_Account, preview, rights: review.Digest) -> (review.Subject, bool) {
	if p == nil || !p.ready || a == nil || a.account != p.request.values[.Account] ||
	   preview == {} || rights == {} {return {}, false}
	owner, ok := saved_principal(p.operation, a)
	if !ok {return {}, false}
	binding := saved_rights_binding(owner.principal, rights)
	return {owner.family, owner.operation, owner.principal, binding, preview, saved_commitment(p)}, true
}

// A spent or expired approval may identify a recovered run. Use a fresh
// approval for execution admission. A read passes the zero Approval.
saved_binding :: proc(subject: review.Subject, approval: review.Approval) -> [32]u8 {
	if subject.family == .Invalid || subject.principal == {} || subject.binding == {} || subject.preview == {} || subject.request == {} {
		return {}
	}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	request_frame(&hash, transmute([]u8)string("noko/office/service-binding/v1"))
	request_frame(&hash, transmute([]u8)subject.operation)
	for part in ([]review.Digest{subject.binding, subject.preview, subject.request, approval.commitment}) {
		framed := part
		request_frame(&hash, framed[:])
	}
	binding: [32]u8
	sha2.final(&hash, binding[:])
	return binding
}

saved_wall_now :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}
