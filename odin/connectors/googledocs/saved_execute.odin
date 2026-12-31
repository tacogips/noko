package connector_googledocs

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:time"
import auth "../auth"
import review "../productivityreview"
import transport "../transport"
import spec "spec"
import flowcore "../../flowcore"
import http "../../../vendor/odin-http-client/odin/http"

@(private)
Saved_Run :: struct {
	plan: ^Prepared,
	guard: ^Guard,
	claimed, claim_denied, sink_published: bool,
}

// Returns the exact initial request. The header array and scratch buffer
// must remain live through use of the returned view. All other text borrows p.
saved_request :: proc(p: ^Prepared, headers: ^[4]http.Field, scratch: ^[80]u8) -> (Saved_Request, bool) {
	if p == nil || !p.ready || headers == nil || scratch == nil {return {}, false}
	c := &COMMANDS[p.request.op]
	kind := Kind.Read
	if c.change != .None {kind = .Write}
	if .Upload in c.traits {kind = .Start}
	call := Call{kind = kind, url = p.url, host = c.host, body = p.body, total = u64(len(p.upload))}
	wire := wire_request(c, call, .Media in c.traits, headers, scratch[:])
	return {
		method = wire.method, host = c.host, url = p.url, account = p.request.values[.Account],
		need = c.need, identity = spec.identity(p.operation), headers = wire.headers,
		body = p.body, upload = p.upload, input = p.input, sink = p.sink,
	}, true
}

@(private)
request_frame :: proc(hash: ^sha2.Context_256, bytes: []u8) {
	length := u64be(len(bytes))
	sha2.update(hash, mem.byte_slice(&length, size_of(length)))
	sha2.update(hash, bytes)
}

@(private)
identity_frame :: proc(hash: ^sha2.Context_256, identity: File_Identity) {
	framed := [3]u64be{u64be(identity.device), u64be(identity.inode), u64be(identity.owner)}
	request_frame(hash, mem.byte_slice(&framed, size_of(framed)))
}

// Commits exact initial wire data and the deterministic continuation policy.
// Every operand is included even when it is a confirmation or local right.
saved_commitment :: proc(p: ^Prepared) -> review.Digest {
	headers: [4]http.Field
	scratch: [80]u8
	req, ok := saved_request(p, &headers, &scratch)
	if !ok {return {}}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for field in ([]string{"noko/office/prepared/v1", req.identity.qualified, req.account, req.host, req.url}) {
		request_frame(&hash, transmute([]u8)field)
	}
	method := u8(req.method)
	request_frame(&hash, mem.byte_slice(&method, size_of(method)))
	for header in req.headers {
		request_frame(&hash, transmute([]u8)header.name)
		request_frame(&hash, transmute([]u8)header.value)
	}
	for name, option in OPTION_NAMES {
		present := option in p.request.seen
		request_frame(&hash, transmute([]u8)name)
		request_frame(&hash, mem.byte_slice(&present, size_of(present)))
		request_frame(&hash, transmute([]u8)p.request.values[option])
	}
	request_frame(&hash, p.input_digest[:])
	for id in ([3]File_Identity{req.input.file, req.input.parent, req.sink.parent}) {
		identity_frame(&hash, id)
	}
	request_frame(&hash, req.body)
	request_frame(&hash, req.upload)
	digest: review.Digest
	sha2.final(&hash, digest[:])
	return digest
}

@(private)
saved_active :: proc(g: ^Guard) -> bool {
	return g.deadline != {} && time.tick_diff(time.tick_now(), g.deadline) > 0 &&
	       !transport.cancelled(g.cancel) && g.active(g.ctx)
}

@(private)
saved_live :: proc(g: ^Guard) -> bool {
	return saved_active(g) && g.live(g.ctx) && saved_active(g)
}

@(private)
saved_lease_live :: proc(s: ^Session, lease: ^auth.Lease) -> bool {
	g := s.saved.guard
	return saved_live(g) && lease.access != nil && lease.login == g.login && lease.generation != 0 &&
	       g.lease_live(g.ctx, lease) &&
	       (!s.saved.claimed || g.claimed_live(g.ctx)) && saved_active(g)
}

@(private)
saved_transport_live :: proc(ctx: rawptr) -> bool {
	s := (^Session)(ctx)
	return saved_lease_live(s, &s.lease)
}

@(private)
saved_before_send :: proc(ctx: rawptr) -> bool {
	s := (^Session)(ctx)
	if !saved_transport_live(ctx) {return false}
	state := s.saved
	if COMMANDS[s.r.op].change == .None || state.claimed {return true}
	g := state.guard
	if !g.claim(g.ctx, state.plan) {
		state.claim_denied = true
		return false
	}
	state.claimed = true
	return saved_transport_live(ctx)
}

@(private)
saved_execute_inner :: proc(session: ^Session, plan: ^Prepared, out: ^strings.Builder) -> Outcome {
	if o := session_lease(session, 0); o.status != .Ok {return o}
	c := &COMMANDS[plan.request.op]
	if .Upload in c.traits {return run_upload(session, plan.url, plan.body, plan.upload, out)}
	if c.change != .None {return run_change(session, plan.url, plan.body, out)}
	if .Media in c.traits {return read_media(session, plan.url, out)}
	if .Page_All in plan.request.seen {
		buffer: [URL_LIMIT]u8
		return read_pages(session, plan.url, buffer[:], out)
	}
	return read_one(session, plan.url, plan.body, out)
}

execute_saved :: proc(env: ^Env, plan: ^Prepared, guard: ^Guard, out: ^strings.Builder) -> Outcome {
	if env == nil || env.client == nil || env.google == nil || env.google.now == nil ||
	   plan == nil || !plan.ready || out == nil || guard == nil || guard.login == {} ||
	   guard.active == nil || guard.live == nil || guard.acquire == nil || guard.lease_live == nil {
		return {status = .Admission_Denied}
	}
	mutation := COMMANDS[plan.request.op].change != .None
	if mutation && (guard.claim == nil || guard.claimed_live == nil || guard.finish == nil) {
		return {status = .Admission_Denied}
	}
	if !saved_live(guard) {return {status = .Cancelled}}
	if plan.sink.path != "" && (guard.sink_live == nil || guard.sink_commit == nil || !guard.sink_live(guard.ctx, plan.sink)) {
		return {status = .Admission_Denied}
	}
	state := Saved_Run{plan = plan, guard = guard}
	session := Session{env = env, r = &plan.request, saved = &state}
	defer session_destroy(&session)
	start := len(out.buf)
	o := saved_execute_inner(&session, plan, out)
	result := out.buf[start:]
	if o.status == .Ok {
		if !flowcore.result_valid(.Plugin, 0, result) {
			o.status = .Response_Invalid if len(result) <= flowcore.MAX_RESULT_BYTES else .Response_Limit
		} else if !saved_transport_live(&session) {
			o.status = .Cancelled
		}
	}
	if o.status != .Ok && o.effect == .Applied {
		o.status, o.effect = .Outcome_Unknown, .Accepted_Unread
	}
	if o.status != .Ok && state.sink_published {o.status, o.effect = .Outcome_Unknown, .Unknown}
	if state.claimed {
		if o.effect == .None {o.effect = .Not_Sent}
		evidence := result if o.status == .Ok else nil
		durable := guard.finish(guard.ctx, o, evidence)
		if !durable && (o.effect == .Applied || o.effect == .Accepted_Unread || o.effect == .Unknown) {
			o.status, o.effect = .Outcome_Unknown, .Unknown
		}
	}
	// The receipt can be durable even when a stopped worker cannot publish.
	if o.status == .Ok && !saved_transport_live(&session) {
		o.status = .Outcome_Unknown if state.claimed || state.sink_published else .Cancelled
	}
	if o.status != .Ok {
		mem.zero_explicit(raw_data(result), len(result))
		resize(&out.buf, start)
	}
	return o
}
