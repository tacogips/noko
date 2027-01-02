#+build darwin
package main

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import ga "../../connectors/gmail/spec"
import gw "../../connectors/gmailwrite"
import review "../../connectors/productivityreview"
import transport "../../connectors/transport"
import fc "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
gmail_action_physical :: proc(d: ^rh.Native_Dispatch) -> review.Physical {
	c := d.connector
	t := c.ticket
	return {review.Digest(c.policy), u64be(c.device), u64be(c.inode), u64be(t.run_id), u32be(t.step), u32be(t.serial),
		u32be(t.wave), u32be(t.item)}
}

@(private)
gmail_action_request :: proc(v: fp.Gmail_Action_View, target: string) -> gw.Saved_Request {
	return {v.operation, v.account, v.selection, target}
}

@(private)
gmail_action_read_request :: proc(v: fp.Gmail_Action_View) -> gmail.Request {
	op: gmail.Operation
	#partial switch v.operation {
	case .Profile: op = .Profile
	case .Labels: op = .Labels
	case .Message_Get: op = .Message_Get
	case .Thread_Get: op = .Thread_Get
	case .Messages_List: op = .Messages_List
	case .Messages_Search: op = .Messages_Search
	case .Threads_List: op = .Threads_List
	case .Attachment_Get: op = .Attachment_Get
	case .Digest: op = .Digest
	}
	o := v.selection.values
	first := v.selection.first
	return {op = op, account = v.account, id = o[.Id], message = o[.Message], q = o[.Q], after = o[.After], save = o[.Save],
		first = first if first != 0 else gmail.DEFAULT_FIRST, has_q = o[.Q] != ""}
}

@(private)
gmail_action_env :: proc(s: ^Gmail_Action_Session, mail: ^transport.Client, a: mem.Allocator) -> gmail.Env {
	left := time.tick_diff(time.tick_now(), s.deadline)
	return {
		client = mail, user = s, cancel = s.cancel, deadline = s.deadline,
		invocation = min(left, rh.GMAIL_INVOCATION_LIMIT), request = rh.GMAIL_READ_LIMIT,
		renew = gmail_action_renew, live = gmail_action_env_live, lease_valid = gmail_action_env_lease_live,
		answer = a, scratch = a,
	}
}

@(private)
gmail_action_workflow_run :: proc(d: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(d) || d.op != .Gmail_Action {return 0, .Refused}
	v, valid := d.view.(fp.Gmail_Action_View)
	g, granted := d.grant.service.(rh.Gmail_Action_Grant)
	if !valid || !granted || v.operation == .Send_Draft {return 0, .Refused}
	if !d.active(d.live_ctx) {return 0, .Stopped}
	home, present := os.lookup_env_alloc("HOME", a)
	if !present {return 0, .Refused}
	defer delete(home, a)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return 0, .Refused}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	b, bound := gmail_action_inspect(home, &store, v.operation, v.account)
	if !bound {return 0, .Refused}

	p := Gmail_Action_Sink{parent = -1}
	defer if p.parent >= 0 {_ = posix.close(p.parent)}
	if g.has_create {
		sink, ok := gmail_action_sink_open(g.create_grant, true)
		if !ok {return 0, .Refused}
		p = sink
	}
	account := gmail_action_account_digest(b, v.operation, v.account)
	rights := gmail_action_rights_digest(account, &g, p.identity)
	preview := gmail_action_preview_digest(d.connector.preview)
	row := ga.get(v.operation)
	deadline := d.deadline
	cap := time.tick_add(d.started, rh.GMAIL_INVOCATION_LIMIT)
	if time.tick_diff(cap, deadline) > 0 {deadline = cap}
	// lifetime: session, store, and dispatch outlive every synchronous
	// connector request and its joined transport watchdog.
	session := Gmail_Action_Session{
		home = home, view = v, store = &store, expected = b, dispatch = d, deadline = deadline,
		cancel = (^transport.Cancel)(d.cancel),
	}
	defer auth.lease_destroy(&session.lease)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	text, build_error := strings.builder_make(a)
	if build_error != nil {return 0, .Failed}
	defer {
		if len(text.buf) != 0 {mem.zero_explicit(raw_data(text.buf), len(text.buf))}
		strings.builder_destroy(&text)
	}

	result := rh.Native_Result.Refused
	if row.effect == .Read {
		if gmail_action_commitment(rights, preview, {}) != d.service_binding {return 0, .Refused}
		if !gmail_action_session_live(&session, true) {return 0, .Stopped}
		result = gmail_action_run_read(&session, &p, &text, a)
	} else {
		result = gmail_action_run_change(&session, &g, account, rights, preview, &text, len(out), a)
	}
	if p.parent >= 0 {
		closed := posix.close(p.parent) == .OK
		p.parent = -1
		if !closed && result == .Ok {result = .Lost}
	}
	if !d.live(d.live_ctx) && result == .Ok {
		result = .Lost if row.effect != .Read || g.has_create else .Stopped
	}
	if !gmail_workflow_store_close(&store) && result == .Ok {
		result = .Lost if row.effect != .Read || g.has_create else .Failed
	}
	if result != .Ok {return 0, result}
	bytes := transmute([]u8)strings.to_string(text)
	if len(bytes) > len(out) || !fc.result_valid(.Plugin, 0, bytes) {
		return 0, .Lost if g.has_create else .Failed
	}
	return copy(out, bytes), .Ok
}

@(private)
gmail_action_run_read :: proc(s: ^Gmail_Action_Session, sink: ^Gmail_Action_Sink, text: ^strings.Builder, a: mem.Allocator) -> rh.Native_Result {
	r := gmail_action_read_request(s.view)
	now := time.tick_now()
	grant := gmail.Grant{account = r.account, op = r.op, readonly = true, expires = s.deadline._nsec, store_read = r.op == .Digest}
	rights := gmail.Context{principal = "google", grants = mem.slice_ptr(&grant, 1), now = now._nsec}
	if r.op == .Digest {
		return gmail_action_digest(s, r, &rights, text, a)
	}
	mail, token: transport.Client
	defer transport.client_close(&mail)
	defer transport.client_close(&token)
	if !gmail_action_clients(&mail, &token) {return .Failed}
	s.token_client = &token
	defer s.token_client = nil
	env := gmail_action_env(s, &mail, a)
	env.ctx = &rights
	if s.view.operation == .Drafts_List || s.view.operation == .Draft_Get {
		reply := gw.saved_draft_read(&env, gmail_action_request(s.view, ""), text)
		return gmail_action_read_status(reply.st)
	}
	if sink.parent >= 0 {
		gate := Gmail_Action_Sink_Gate{session = s, env = &env, parent = sink.identity, path = r.save}
		st := gmail.saved_attachment(&env, r, sink.parent, sink.leaf, {&gate, gmail_action_sink_claim}, text)
		if !gate.claimed {return gmail_action_read_status(st)}
		verdict := gmail_action_read_status(st)
		receipt := review.Receipt{state = .Not_Sent}
		switch {
		case st == .Ok:
			bytes := transmute([]u8)strings.to_string(text^)
			receipt = {state = .Applied, result = gw.saved_hash(bytes), bytes = u64be(len(bytes))}
		case env.reason == .Answer_Lost:
			receipt.state, verdict = .Accepted_Unread, .Lost
		case env.reason == .File_Unsynced:
			receipt.state, verdict = .Unknown, .Lost
		}
		if !gmail_action_sink_finish(&gate, receipt) {return .Lost}
		return verdict
	}
	return gmail_action_read_status(gmail.execute(&env, r, text))
}

@(private)
gmail_action_read_status :: proc(st: gmail.Status) -> rh.Native_Result {
	#partial switch st {
	case .Ok: return .Ok
	case .Denied: return .Refused
	case .Cancelled, .Timeout: return .Stopped
	}
	return .Failed
}

@(private)
gmail_action_digest :: proc(s: ^Gmail_Action_Session, req: gmail.Request, rights: ^gmail.Context,
                           out: ^strings.Builder, a: mem.Allocator) -> rh.Native_Result {
	// Same namespace, directory type and sidecar checks as native collect.
	d := s.dispatch
	work := rh.Native_Gmail_Work{live = d.live, live_ctx = d.live_ctx, deadline = s.deadline}
	name: [65]u8
	checkpoint := Gmail_Workflow_Collection{work = &work, store = s.store, home = s.home, folder = -1,
		name = gmail_collection_namespace(s.view.account, s.expected.login, &name)}
	defer if checkpoint.folder >= 0 {_ = posix.close(checkpoint.folder)}
	st := gmail_collection_prepare(&checkpoint, false)
	if st == .Invalid {return .Refused}
	if st != .Ok {return gmail_action_read_status(st)}
	path_buffer: [CATALOG_PATH_BUF]u8
	folder, found := catalog_run_fd_path(i32(checkpoint.folder), &path_buffer)
	if !found || !strings.has_suffix(folder, string(name[:64])) {return .Failed}
	env := gmail_action_env(s, nil, a)
	env.ctx, env.store_root, env.renew = rights, folder, nil
	if !gmail_action_session_live(s, true) || !gmail_collection_files_live(&checkpoint) {return .Stopped}
	st = gmail.execute(&env, req, out)
	intact := gmail_collection_files_live(&checkpoint)
	closed := posix.close(checkpoint.folder) == .OK
	checkpoint.folder = -1
	if !intact || !closed {return .Failed}
	if st == .Invalid && env.reason == .Not_Collected {return .Refused}
	return gmail_action_read_status(st)
}

@(private)
Gmail_Action_Claim_Gate :: struct {
	session: ^Gmail_Action_Session,
	dir: posix.FD,
	key: ^Gmail_Action_Key,
	plan: ^Gmail_Action_Review,
	physical: review.Physical,
}

@(private)
gmail_action_before_effect :: proc(ctx: rawptr) -> bool {
	g := (^Gmail_Action_Claim_Gate)(ctx)
	return gmail_action_session_live(g.session, true) && gmail_action_review_linked(g.session.store.app, g.dir) &&
	       gmail_action_review_consume(g.dir, g.key, g.plan, g.physical)
}

@(private)
gmail_action_run_change :: proc(s: ^Gmail_Action_Session, grant: ^rh.Gmail_Action_Grant, account, rights, preview: review.Digest,
                                text: ^strings.Builder, capacity: int, a: mem.Allocator) -> rh.Native_Result {
	dir := gmail_action_review_open(s.store.app, false)
	if dir < 0 {return .Refused}
	pinned := dir
	defer if pinned >= 0 {_ = posix.close(pinned)}
	key: Gmail_Action_Key
	defer mem.zero_explicit(&key, size_of(key))
	if !gmail_action_review_key(dir, false, &key) {return .Refused}
	plan, ok := gmail_action_approval(dir, &key, grant, account, rights, preview, true)
	if !ok || gmail_action_commitment(rights, preview, plan.tag) != s.dispatch.service_binding {return .Refused}
	payload, loaded := gmail_action_review_payload(dir, &plan, a)
	defer gw.saved_plan_destroy(&payload)
	if !loaded || !gmail_action_review_linked(s.store.app, dir) {return .Refused}
	if !gmail_action_session_live(s, true) {return .Stopped}
	mail, token: transport.Client
	defer transport.client_close(&mail)
	defer transport.client_close(&token)
	if !gmail_action_clients(&mail, &token) {return .Failed}
	s.token_client = &token
	defer s.token_client = nil
	env := gmail_action_env(s, &mail, a)
	gate := Gmail_Action_Claim_Gate{session = s, dir = dir, key = &key, plan = &plan, physical = gmail_action_physical(s.dispatch)}
	guard := gw.Saved_Guard{ctx = &gate, claim = gmail_action_before_effect, deadline = s.deadline}
	send := grant.allowance == .Send
	req := gmail_action_request(s.view, grant.target)
	result := gw.saved_execute(&env, req, payload.original, plan.request, {payload.body, payload.upload},
		{asked = send, granted = send}, &guard, text)
	if !guard.claimed {
		// A durable fence with our ticket can exist when private payload
		// cleanup failed. The before-send hook still refused the request.
		if marker, claimed := gmail_action_claim_load(dir, &key, &plan); claimed && marker.physical == gate.physical {
			_ = gmail_action_review_finish(dir, &key, &plan, gate.physical, {state = .Not_Sent})
			return .Stopped
		}
		if result.st == .Stale || result.st == .Denied {return .Refused}
		if result.st == .Cancelled || !gmail_action_session_live(s, false) {return .Stopped}
		return .Failed
	}
	receipt: review.Receipt
	verdict := rh.Native_Result.Failed
	bytes := transmute([]u8)strings.to_string(text^)
	switch {
	case result.unknown:
		receipt.state, verdict = .Unknown, .Lost
	case result.trouble.problem == .Accepted_Unread:
		receipt.state, verdict = .Accepted_Unread, .Lost
	case result.st == .Ok:
		if len(bytes) > capacity || !fc.result_valid(.Plugin, 0, bytes) {
			receipt.state = .Accepted_Unread
		} else {
			receipt.state, verdict = .Applied, .Ok
			receipt.bytes, receipt.result = u64be(len(bytes)), gw.saved_hash(bytes)
			gmail_action_receipt_id(bytes, &receipt)
		}
	case !guard.attempted:
		receipt.state, verdict = .Not_Sent, .Stopped
	case:
		receipt.state = .Rejected
	}
	durable := gmail_action_review_linked(s.store.app, dir) &&
	           gmail_action_review_finish(dir, &key, &plan, gate.physical, receipt)
	closed := posix.close(pinned) == .OK
	pinned = -1
	if !durable || !closed {return .Lost}
	return verdict
}

@(private)
gmail_action_receipt_id :: proc(bytes: []u8, receipt: ^review.Receipt) {
	value, err := json.parse(bytes, .JSON, false, context.temp_allocator)
	if err != .None {return}
	root, ok := value.(json.Object)
	if !ok {return}
	data, object := root["data"].(json.Object)
	if !object {return}
	if id, present := gmail.string_field(data, "id"); present && ga.identifier(id) {
		copy(receipt.id[:], id)
		receipt.count = 1
	}
}
