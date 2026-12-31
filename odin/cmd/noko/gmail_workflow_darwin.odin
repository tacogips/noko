#+build darwin
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

// Launch and recovery must install the same providers and grant checks.
@(private)
gmail_workflow_adapter :: proc() -> rh.Native_Gmail_Adapter {
	return {
		accepts = gmail_workflow_accepts, binding = gmail_workflow_binding,
		collect = gmail_workflow_collect,
		approval = gmail_workflow_draft_approval, draft = gmail_workflow_draft,
	}
}

@(private)
gmail_workflow_registry :: proc(family_id, operation, scope: string, effect: registry.Effect) -> bool {
	family, registered := registry.find(family_id)
	if !registered || len(family.hosts) != 1 || family.hosts[0] != "gmail.googleapis.com" ||
	   len(family.credential_hosts) != 1 || family.credential_hosts[0] != family.hosts[0] ||
	   family.credential_header != "Authorization" || family.credential_prefix != "Bearer " {return false}
	for row in family.operations {
		if row.id == operation {return row.scope == scope && row.effect == effect}
	}
	return false
}

@(private)
gmail_workflow_accepts :: proc(_: rawptr, op: fp.Native_Op, view: fp.Gmail_View) -> bool {
	if !fp.gmail_view_valid(op, view) {return false}
	if op == .Gmail_Draft_Create {
		role, defined := google.scopes_for({.Gmail, .Draft})
		return defined && len(role) == 2 &&
		       (role[0] == rh.GMAIL_READER_SCOPE && role[1] == rh.GMAIL_COMPOSE_SCOPE ||
		        role[1] == rh.GMAIL_READER_SCOPE && role[0] == rh.GMAIL_COMPOSE_SCOPE) &&
		       gmail_workflow_registry("gmail-write", "draft_create", rh.GMAIL_COMPOSE_SCOPE, .Write)
	}
	name := "collect" if op == .Gmail_Collect else "resume"
	return gmail_workflow_registry("gmail", name, rh.GMAIL_READER_SCOPE, .Read) &&
	       gmail_workflow_registry("gmail", "messages_list", rh.GMAIL_READER_SCOPE, .Read) &&
	       gmail_workflow_registry("gmail", "message_get", rh.GMAIL_READER_SCOPE, .Read)
}

@(private)
gmail_workflow_scopes :: proc(op: fp.Native_Op, scopes: string) -> bool {
	if op == .Gmail_Draft_Create {
		// Google normally stores sorted scopes. Either order denotes this exact set.
		return scopes == rh.GMAIL_COMPOSE_SCOPE + " " + rh.GMAIL_READER_SCOPE ||
		       scopes == rh.GMAIL_READER_SCOPE + " " + rh.GMAIL_COMPOSE_SCOPE
	}
	return fp.gmail_operation(op) && scopes == rh.GMAIL_READER_SCOPE
}

@(private)
Gmail_Workflow_Store :: struct {
	app: posix.FD,
	app_open: bool,
	credentials: auth.Store,
	binding: rh.Native_Gmail_Binding,
}

@(private)
gmail_workflow_store_close :: proc(store: ^Gmail_Workflow_Store) -> bool {
	// This owner acquired both handles here. Use their close results at the
	// admission boundary instead of losing a close error inside auth.close.
	credentials_ok := !store.credentials.open || posix.close(posix.FD(store.credentials.dir)) == .OK
	app_ok := !store.app_open || posix.close(store.app) == .OK
	store^ = {}
	return credentials_ok && app_ok
}

@(private)
gmail_workflow_store_open :: proc(home: string) -> (Gmail_Workflow_Store, bool) {
	app, ready := approot.open(home, .App, false)
	if ready != .Ready {return {}, false}
	store := Gmail_Workflow_Store{app = posix.FD(app), app_open = true}
	published := false
	defer if !published {_ = gmail_workflow_store_close(&store)}
	buf: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, buf[:])
	if !located {return {}, false}
	root, joined := strings.concatenate({path, "/credentials"}, context.allocator)
	if joined != nil {return {}, false}
	defer delete(root)
	credentials, opened := auth.open(root, false)
	if opened != .Ok {return {}, false}
	store.credentials = credentials
	app_info, cred_info, google_info: posix.stat_t
	if posix.fstat(store.app, &app_info) != .OK ||
	   posix.fstat(posix.FD(store.credentials.dir), &cred_info) != .OK ||
	   posix.fstatat(posix.FD(store.credentials.dir), google.SERVICE, &google_info, {.SYMLINK_NOFOLLOW}) != .OK {return {}, false}
	store.binding = {app_device = u64(app_info.st_dev), app_inode = u64(app_info.st_ino),
	                 credential_device = u64(cred_info.st_dev), credential_inode = u64(cred_info.st_ino),
	                 google_device = u64(google_info.st_dev), google_inode = u64(google_info.st_ino)}
	if !gmail_workflow_store_live(&store, home) {return {}, false}
	published = true
	return store, true
}

// Uses directory identity checks only. Safe as an auth acquisition policy
// callback, including when auth owns the account lock.
@(private)
gmail_workflow_store_live :: proc(store: ^Gmail_Workflow_Store, home: string) -> bool {
	app, ready := approot.open(home, .App, false)
	if ready != .Ready {return false}
	app_info, info, service_info: posix.stat_t
	binding := store.binding
	live := posix.fstat(posix.FD(app), &app_info) == .OK &&
	        u64(app_info.st_dev) == binding.app_device && u64(app_info.st_ino) == binding.app_inode &&
	        posix.fstatat(posix.FD(app), "credentials", &info, {.SYMLINK_NOFOLLOW}) == .OK &&
	        u64(info.st_dev) == binding.credential_device && u64(info.st_ino) == binding.credential_inode &&
	        gmail_workflow_private_dir(&info) &&
	        posix.fstatat(posix.FD(store.credentials.dir), google.SERVICE, &service_info, {.SYMLINK_NOFOLLOW}) == .OK &&
	        u64(service_info.st_dev) == binding.google_device && u64(service_info.st_ino) == binding.google_inode &&
	        gmail_workflow_private_dir(&service_info)
	closed := posix.close(posix.FD(app)) == .OK
	return live && closed
}

@(private)
gmail_workflow_private_dir :: proc(info: ^posix.stat_t) -> bool {
	return posix.S_ISDIR(info.st_mode) && info.st_uid == posix.geteuid() &&
	       u32(transmute(posix._mode_t)info.st_mode) & 0o7777 == 0o700
}

@(private)
gmail_workflow_summary_ok :: proc(view: fp.Gmail_View, summary: auth.Summary) -> bool {
	return summary.state == .Active && summary.login != {} && summary.generation != 0 &&
	       summary.expires_at > 0 && summary.subject == "" && gmail_workflow_scopes(view.operation, summary.scopes)
}

@(private)
gmail_workflow_binding :: proc(_: rawptr, op: fp.Native_Op, view: fp.Gmail_View) -> (rh.Native_Gmail_Binding, bool) {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, false}
	defer delete(home)
	return gmail_workflow_binding_at(home, op, view)
}

@(private)
gmail_workflow_binding_at :: proc(home: string, op: fp.Native_Op, view: fp.Gmail_View) -> (rh.Native_Gmail_Binding, bool) {
	if !gmail_workflow_accepts(nil, op, view) {return {}, false}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, false}
	summary, checked := auth.inspect(&store.credentials, google.SERVICE, view.account)
	defer auth.summary_destroy(&summary)
	binding := store.binding
	binding.login = ([16]u8)(summary.login)
	live := gmail_workflow_store_live(&store, home)
	closed := gmail_workflow_store_close(&store)
	if !live || !closed || checked != .Ok || !gmail_workflow_summary_ok(view, summary) {return {}, false}
	return binding, true
}

@(private)
gmail_workflow_now :: proc(_: rawptr) -> i64 {
	return time.time_to_unix(time.now())
}

@(private)
Gmail_Workflow_Lease_Policy :: struct {
	work: ^rh.Native_Gmail_Work,
	store: ^Gmail_Workflow_Store,
	home: string,
}

@(private)
gmail_workflow_refresh_allowed :: proc(ctx: rawptr) -> bool {
	policy := (^Gmail_Workflow_Lease_Policy)(ctx)
	work := policy.work
	return work.active(work.live_ctx) && gmail_workflow_store_live(policy.store, policy.home)
}

// The caller owns a successful lease. Use rejected=0 for the first lease,
// then only pass a generation that this job received a 401 for.
@(private)
gmail_workflow_lease :: proc(work: ^rh.Native_Gmail_Work, client: ^transport.Client, rejected: u64 = 0) -> (auth.Lease, auth.Status) {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, .Unsafe}
	defer delete(home)
	return gmail_workflow_lease_at(home, work, client, rejected)
}

@(private)
gmail_workflow_lease_at :: proc(home: string, work: ^rh.Native_Gmail_Work, client: ^transport.Client, rejected: u64 = 0) -> (auth.Lease, auth.Status) {
	if work == nil || work.live == nil || work.active == nil || work.cancel == nil ||
	   !work.live(work.live_ctx) || !gmail_workflow_accepts(nil, work.view.operation, work.view) ||
	   work.binding.login == {} {return {}, .Conflict}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, .Unsafe}
	store.binding.login = work.binding.login
	if store.binding != work.binding {
		_ = gmail_workflow_store_close(&store)
		return {}, .Conflict
	}
	// lifetime: policy, env and store outlive synchronous acquisition and transport.
	policy := Gmail_Workflow_Lease_Policy{work, &store, home}
	env := google.Env{
		store = &store.credentials, client = client, now = gmail_workflow_now,
		cancel = (^transport.Cancel)(work.cancel), deadline = work.deadline,
		admission = {&policy, gmail_workflow_refresh_allowed}, ctx = &policy,
		exact_refresh_scope = rh.GMAIL_READER_SCOPE if work.view.operation != .Gmail_Draft_Create else "",
		refresh_exact_scope_set = work.view.operation == .Gmail_Draft_Create,
	}
	pick := google.acquisition(&env, work.view.account, rejected)
	pick.bound = auth.Login(work.binding.login)
	pick.cancelled = proc(ctx: rawptr) -> bool {
		g := (^google.Env)(ctx)
		p := (^Gmail_Workflow_Lease_Policy)(g.ctx)
		return !p.work.active(p.work.live_ctx)
	}
	pick.allows_ctx = &policy
	pick.allows = proc(ctx: rawptr, scopes: string) -> bool {
		p := (^Gmail_Workflow_Lease_Policy)(ctx)
		return gmail_workflow_scopes(p.work.view.operation, scopes) && gmail_workflow_refresh_allowed(ctx)
	}
	left := time.tick_diff(time.tick_now(), work.deadline)
	if left <= 0 {
		_ = gmail_workflow_store_close(&store)
		return {}, .Cancelled
	}
	pick.wait = i64(min(left, rh.GMAIL_READ_LIMIT))
	lease, summary, st := auth.acquire_with_summary(&store.credentials, pick)
	defer auth.summary_destroy(&summary)
	closed := gmail_workflow_store_close(&store)
	if st != .Ok || !closed || !gmail_workflow_summary_ok(work.view, summary) ||
	   !gmail_workflow_lease_live_at(home, work, &lease) {
		auth.lease_destroy(&lease)
		if st != .Ok {return {}, st}
		return {}, .Conflict
	}
	return lease, .Ok
}

// Call immediately before the send, including the transport admission
// callback, and before committing data fetched with this lease.
@(private)
gmail_workflow_lease_live :: proc(work: ^rh.Native_Gmail_Work, lease: ^auth.Lease) -> bool {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return false}
	defer delete(home)
	return gmail_workflow_lease_live_at(home, work, lease)
}

@(private)
gmail_workflow_lease_live_at :: proc(home: string, work: ^rh.Native_Gmail_Work, lease: ^auth.Lease) -> bool {
	if work == nil || work.live == nil || work.active == nil || lease == nil || lease.access == nil ||
	   ([16]u8)(lease.login) != work.binding.login || !work.live(work.live_ctx) {return false}
	now := gmail_workflow_now(nil)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return false}
	summary, st := auth.inspect(&store.credentials, google.SERVICE, work.view.account)
	defer auth.summary_destroy(&summary)
	store.binding.login = ([16]u8)(summary.login)
	live := gmail_workflow_store_live(&store, home) && store.binding == work.binding
	closed := gmail_workflow_store_close(&store)
	return live && closed && st == .Ok && gmail_workflow_summary_ok(work.view, summary) &&
	       summary.generation == lease.generation && summary.expires_at == lease.expires_at && work.active(work.live_ctx)
}
