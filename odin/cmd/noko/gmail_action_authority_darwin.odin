#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import ga "../../connectors/gmail/spec"
import gw "../../connectors/gmailwrite"
import hex "../../connectors/gmailwrite/intent"
import google "../../connectors/google"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
Gmail_Action_Session :: struct {
	home: string,
	view: fp.Gmail_Action_View,
	store: ^Gmail_Workflow_Store,
	expected: rh.Native_Gmail_Binding,
	dispatch: ^rh.Native_Dispatch,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	token_client: ^transport.Client,
	lease: auth.Lease,
	rejected: bool,
}

@(private)
gmail_action_scope_set :: proc(op: ga.ID, scopes: string) -> bool {
	access := google.Access.Reader
	switch ga.get(op).role {
	case .Reader: access = .Reader
	case .Draft: access = .Draft
	case .Sender: access = .Sender
	case .Threads: access = .Threads
	case .Message_Box: access = .Message_Box
	case .Invalid: return false
	}
	wanted, ok := google.scopes_for({.Gmail, access})
	if !ok || len(wanted) > 8 || scopes == "" {return false}
	seen: [8]bool
	rest := scopes
	count := 0
	for {
		word, sep, tail := strings.partition(rest, " ")
		found := false
		for scope, i in wanted {
			if word != scope {continue}
			if seen[i] {return false}
			seen[i], found = true, true
			count += 1
			break
		}
		if !found {return false}
		if sep == "" {return count == len(wanted)}
		rest = tail
	}
}

@(private)
gmail_action_summary_ok :: proc(op: ga.ID, summary: auth.Summary) -> bool {
	return summary.state == .Active && summary.login != {} && summary.generation != 0 &&
	       summary.expires_at > 0 && summary.subject == "" && summary.policy == "" &&
	       gmail_action_scope_set(op, summary.scopes)
}

@(private)
gmail_action_inspect :: proc(home: string, store: ^Gmail_Workflow_Store, op: ga.ID, account: string) -> (rh.Native_Gmail_Binding, bool) {
	if !gw.saved_registry_valid(op) || !ga.account_name(account) {return {}, false}
	summary, renewable, st := auth.gmail_action_inspect(&store.credentials, account)
	defer auth.summary_destroy(&summary)
	now := gmail_workflow_now(nil)
	if st != .Ok || now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN ||
	   (!renewable && summary.expires_at <= now + auth.EXPIRY_MARGIN) ||
	   !gmail_action_summary_ok(op, summary) || !gmail_workflow_store_live(store, home) {return {}, false}
	binding := store.binding
	binding.login = ([16]u8)(summary.login)
	return binding, true
}

@(private)
gmail_action_hash_frame :: proc(h: ^sha2.Context_256, text: string) {
	frame := u64be(len(text))
	sha2.update(h, (cast(^[8]u8)&frame)[:])
	sha2.update(h, transmute([]u8)text)
}

@(private)
gmail_action_account_digest :: proc(b: rh.Native_Gmail_Binding, op: ga.ID, account: string) -> (d: review.Digest) {
	row := ga.get(op)
	login := b.login
	roots := [6]u64be{u64be(b.app_device), u64be(b.app_inode), u64be(b.credential_device), u64be(b.credential_inode),
		u64be(b.google_device), u64be(b.google_inode)}
	h: sha2.Context_256
	sha2.init_256(&h)
	for field in ([9]string{"noko-gmail-action-account-1", rh.NATIVE_CATALOG_OWNER, account, row.name, row.registry_family,
		row.registry_id, row.scope, gw.MAILBOX_HOST, transmute(string)login[:]}) {
		gmail_action_hash_frame(&h, field)
	}
	enums := [3]u8{ga.VERSION, u8(row.role), u8(row.effect)}
	sha2.update(&h, enums[:])
	sha2.update(&h, (cast(^[48]u8)&roots)[:])
	sha2.final(&h, d[:])
	return
}

@(private)
gmail_action_rights_digest :: proc(account: review.Digest, g: ^rh.Gmail_Action_Grant, sink: [2]u64be) -> (d: review.Digest) {
	identity := account
	parent := sink
	h: sha2.Context_256
	sha2.init_256(&h)
	for field in ([5]string{"noko-gmail-action-rights-1", g.create_grant, g.reader_grant, g.target, transmute(string)identity[:]}) {
		gmail_action_hash_frame(&h, field)
	}
	flags := [5]u8{u8(g.has_create), u8(g.has_reader), u8(g.has_target), u8(g.store_read), u8(g.allowance)}
	sha2.update(&h, flags[:])
	sha2.update(&h, (cast(^[16]u8)&parent)[:])
	sha2.final(&h, d[:])
	return
}

@(private)
gmail_action_preview_digest :: proc(p: rh.Native_Connector_Preview) -> (d: review.Digest) {
	v := p
	h: sha2.Context_256
	sha2.init_256(&h)
	for field in ([6]string{"noko-gmail-action-preview-1", v.snapshot.id, v.step, transmute(string)v.snapshot.authority[:],
		transmute(string)v.source[:], transmute(string)v.instance[:]}) {gmail_action_hash_frame(&h, field)}
	seq := u64be(v.snapshot.sequence)
	sha2.update(&h, (cast(^[8]u8)&seq)[:])
	sha2.final(&h, d[:])
	return
}

@(private)
gmail_action_commitment :: proc(rights, preview, tag: review.Digest) -> (d: [32]u8) {
	a, b, c := rights, preview, tag
	h: sha2.Context_256
	sha2.init_256(&h)
	gmail_action_hash_frame(&h, "noko-gmail-action-service-binding-1")
	sha2.update(&h, a[:])
	sha2.update(&h, b[:])
	sha2.update(&h, c[:])
	sha2.final(&h, d[:])
	return
}

@(private)
gmail_action_approval :: proc(dir: posix.FD, key: ^Gmail_Action_Key, g: ^rh.Gmail_Action_Grant,
                              account, rights, preview: review.Digest, fresh: bool) -> (Gmail_Action_Review, bool) {
	id: review.ID
	tag: review.Digest
	if !hex.hex_decode(g.apply, id[:]) || !hex.hex_decode(g.confirm, tag[:]) {return {}, false}
	plan, ok := gmail_action_review_load(dir, key, id)
	if !ok || plan.operation != u8(g.operation) || plan.account != account || plan.binding != rights ||
	   plan.preview != preview || !gmail_action_equal(plan.tag, tag) ||
	   fresh && !gmail_action_review_current(&plan, dir) {return {}, false}
	return plan, true
}

@(private)
gmail_action_workflow_bind :: proc(v: fp.Gmail_Action_View, g: ^rh.Gmail_Action_Grant,
                                 preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	granted: rh.Service_Grant
	if g == nil {return {}, false}
	granted = g^
	if !rh.native_service_grant_matches(&granted, .Gmail_Action, v) || v.operation == .Send_Draft ||
	   !rh.catalog_coord_valid(preview.snapshot) || !rh.catalog_id_valid(preview.step) || preview.source == {} ||
	   preview.instance == {} {return {}, false}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, false}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, false}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	binding, bound := gmail_action_inspect(home, &store, v.operation, v.account)
	if !bound {return {}, false}
	sink: [2]u64be
	if g.has_create {
		p, checked := gmail_action_sink_open(g.create_grant, fresh)
		if !checked {return {}, false}
		sink = p.identity
		if posix.close(p.parent) != .OK {return {}, false}
	}
	account := gmail_action_account_digest(binding, v.operation, v.account)
	rights := gmail_action_rights_digest(account, g, sink)
	view := gmail_action_preview_digest(preview)
	tag: review.Digest
	if ga.get(v.operation).effect != .Read {
		dir := gmail_action_review_open(store.app, false)
		if dir < 0 {return {}, false}
		key: Gmail_Action_Key
		defer mem.zero_explicit(&key, size_of(key))
		valid := gmail_action_review_key(dir, false, &key)
		if valid {
			plan, ok := gmail_action_approval(dir, &key, g, account, rights, view, fresh)
			valid, tag = ok, plan.tag
		}
		linked := gmail_action_review_linked(store.app, dir)
		closed := posix.close(dir) == .OK
		if !valid || !linked || !closed {return {}, false}
	}
	if !gmail_workflow_store_close(&store) {return {}, false}
	return gmail_action_commitment(rights, view, tag), true
}

@(private)
gmail_action_session_live :: proc(s: ^Gmail_Action_Session, full: bool) -> bool {
	if time.tick_diff(time.tick_now(), s.deadline) <= 0 || !gmail_workflow_store_live(s.store, s.home) {return false}
	if s.dispatch == nil {return true}
	if full {return s.dispatch.live(s.dispatch.live_ctx)}
	return s.dispatch.active(s.dispatch.live_ctx)
}

@(private)
gmail_action_env_live :: proc(env: ^gmail.Env) -> bool {
	s := (^Gmail_Action_Session)(env.user)
	if env.ctx != nil {env.ctx.now = time.tick_now()._nsec}
	return gmail_action_session_live(s, true)
}

@(private)
gmail_action_env_lease_live :: proc(env: ^gmail.Env) -> bool {
	s := (^Gmail_Action_Session)(env.user)
	if s.lease.access == nil || ([16]u8)(s.lease.login) != s.expected.login || !gmail_action_session_live(s, true) {return false}
	now := gmail_workflow_now(nil)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN || s.lease.expires_at <= now + auth.EXPIRY_MARGIN {return false}
	summary, st := auth.inspect(&s.store.credentials, google.SERVICE, s.view.account, include_policy = true)
	defer auth.summary_destroy(&summary)
	return st == .Ok && gmail_action_summary_ok(s.view.operation, summary) && summary.login == s.lease.login &&
	       summary.generation == s.lease.generation && summary.expires_at == s.lease.expires_at &&
	       gmail_action_session_live(s, false)
}

@(private)
gmail_action_renew :: proc(env: ^gmail.Env, rejected: bool) -> gmail.Status {
	s := (^Gmail_Action_Session)(env.user)
	if !gmail_action_session_live(s, true) {return .Cancelled}
	generation: u64
	now := gmail_workflow_now(nil)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN {return .Auth}
	if rejected {
		if s.rejected || s.lease.access == nil {return .Auth}
		s.rejected, generation = true, s.lease.generation
	} else if s.lease.access != nil && s.lease.expires_at > now + auth.EXPIRY_MARGIN {
		return .Ok if gmail_action_env_lease_live(env) else .Denied
	}
	// lifetime: the environment and session outlive synchronous refresh.
	token := google.Env{
		store = &s.store.credentials, client = s.token_client, now = gmail_workflow_now,
		cancel = s.cancel, deadline = s.deadline, ctx = s, refresh_exact_scope_set = true,
		admission = {s, proc(ctx: rawptr) -> bool {return gmail_action_session_live((^Gmail_Action_Session)(ctx), false)}},
	}
	pick := google.acquisition(&token, s.view.account, generation)
	pick.bound = auth.Login(s.expected.login)
	pick.allows_ctx = s
	pick.allows = proc(ctx: rawptr, scopes: string) -> bool {
		session := (^Gmail_Action_Session)(ctx)
		return gmail_action_scope_set(session.view.operation, scopes) && gmail_action_session_live(session, false)
	}
	left := time.tick_diff(time.tick_now(), s.deadline)
	if left <= 0 {return .Cancelled}
	pick.wait = i64(min(left, rh.GMAIL_READ_LIMIT))
	lease, summary, st := auth.acquire_with_summary(&s.store.credentials, pick)
	defer auth.summary_destroy(&summary)
	if st != .Ok || !gmail_action_summary_ok(s.view.operation, summary) || ([16]u8)(summary.login) != s.expected.login {
		auth.lease_destroy(&lease)
		return .Cancelled if st == .Cancelled else .Auth
	}
	auth.lease_destroy(&s.lease)
	s.lease, env.bearer = lease, lease.access
	env.renewals += 1
	return .Ok if gmail_action_env_lease_live(env) else .Denied
}

@(private)
gmail_action_clients :: proc(mail, token: ^transport.Client) -> bool {
	gmail_family, gmail_ok := registry.find("gmail")
	auth_family, auth_ok := registry.find(google.SERVICE)
	if !gmail_ok || !auth_ok {return false}
	return transport.client_open(mail, {hosts = gmail_family.hosts}) == .None &&
	       transport.client_open(token, {hosts = auth_family.hosts}) == .None
}
