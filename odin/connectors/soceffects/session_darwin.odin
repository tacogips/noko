package soc_effects

import "core:mem"
import "core:sys/posix"
import "core:time"
import store "../intentstore"
import "core:unicode/utf8"
import http "../../../vendor/odin-http-client/odin/http"
import transport "../transport"
import secret "../secret"

@(private)
live :: proc(ctx: ^Context) -> (current: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Liveness, {0 = 1})
		defer store.race_end(scope, i64(current))
	}
	return ctx != nil && ctx.deadline != {} && time.tick_diff(time.tick_now(), ctx.deadline) > 0 &&
		!transport.cancelled(ctx.cancel) && ctx.live != nil && ctx.live(ctx.user)
}

@(private)
allowed :: proc(ctx: ^Context, auth: Authorization) -> (admitted: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Authorization,
			{i64(auth.point), i64(auth.purpose), i64(auth.phase), i64(auth.access.family), i64(auth.access.operation), i64(auth.method)})
		defer store.race_end(scope, i64(admitted))
		race_authorization(auth)
	}
	return valid_access(auth.access) && live(ctx) && ctx.authorize != nil && ctx.authorize(ctx.user, auth)
}

@(private)
cut :: proc(ctx: ^Context, at: Fault, ordinal: u32) -> (proceed: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Cut, {0 = i64(at), 1 = i64(ordinal)})
		defer store.race_end(scope, i64(proceed))
	}
	return ctx.fault == nil || ctx.fault(ctx.user, at, ordinal)
}

@(private)
Send_Gate :: struct {
	ctx: ^Context,
	auth: Authorization,
	wire: ^Wire,
	digest: Digest,
	entered: bool,
	freshness: ^Record,
	paired: ^Authorization,
}

@(private)
ongoing :: proc(user: rawptr) -> bool {
	g := cast(^Send_Gate)user
	return allowed(g.ctx, g.auth) && (g.paired == nil || allowed(g.ctx, g.paired^))
}

@(private)
first_write :: proc(user: rawptr) -> (admitted: bool) {
	when store.RACE_AUDIT {defer store.race_point(.Predicate, i64(admitted), {0 = 32})}
	g := cast(^Send_Gate)user
	if g.entered || !ongoing(g) || (g.freshness != nil && !fresh(g.ctx, g.freshness)) {return false}
	if g.wire.file != nil && !file_current(g.wire.file) {return false}
	sealed, valid := wire_digest(g.wire)
	if !race_predicate(27, valid && sealed == g.digest, g.auth.phase) {return false}
	g.entered = true
	return true
}

@(private)
Session :: struct {
	client: transport.Client,
	hosts: [1]string,
}

@(private)
exchange :: proc(ctx: ^Context, auth: Authorization, wire: ^Wire, digest: Digest,
                 allocator: mem.Allocator, session: ^Session, freshness: ^Record = nil, stream: http.Stream_Proc = nil, stream_user: rawptr = nil,
                 paired: ^Authorization = nil) -> (returned: Response, problem: transport.Failure, entered: bool) {
	when store.RACE_AUDIT {
		scope := store.race_begin(.Exchange, {0 = i64(auth.phase)})
		defer store.race_end(scope, i64(problem.code), {0 = i64(entered), 1 = i64(returned.status)})
	}
	if wire.streamed != (stream != nil) {return {}, {code = .Invalid_Request}, false}
	if !wire_host_allowed(auth.access.family, wire) ||
	   (wire.x_upload == .Status && (auth.point != .Reconcile || auth.access.operation != 78)) ||
	   (wire.x_upload != .Invalid && wire.x_upload != .Status &&
	    (auth.point != .Apply || auth.access.operation < 18 || auth.access.operation > 20)) {
		return {}, {code = .Host_Refused}, false
	}
	auth := auth
	auth.http_authority, auth.http_target = wire.authority, wire.target
	auth.method, auth.wire, auth.x_upload = wire.method, digest, wire.x_upload
	if wire.file != nil {auth.file_path = wire.file.path}
	if !allowed(ctx, auth) || (paired != nil && !allowed(ctx, paired^)) {return {}, {code = .Cancelled}, false}
	session.hosts[0] = wire.authority
	if e := transport.client_open(&session.client, {hosts = session.hosts[:], test = ctx.test_transport}, allocator); e != .None {
		return {}, {code = e}, false
	}
	url: [MAX_TARGET + 261]u8
	n := copy(url[:], "https://")
	n += copy(url[n:], wire.authority)
	n += copy(url[n:], "/" if wire.sealed_target != nil else wire.target)
	headers := wire.headers
	combined: [33]Field
	if auxiliary, present := wire.developer_token.?; present {
		value := secret.expose(auxiliary.value)
		if auth.access.family != .Google_Marketing || value == "" || !secret.visible(value) {
			return {}, {code = .Invalid_Request}, false
		}
		count := copy(combined[:], headers)
		combined[count] = {auxiliary.header, value}
		headers = combined[:count+1]
	}
	source := http.Source(wire.body)
	spool: posix.FD = -1
	if wire.file != nil {
		source = http.File_Region{i32(wire.file.fd), wire.region.offset, wire.region.length}
		if len(wire.prefix) != 0 || len(wire.suffix) != 0 {
			spool, source = multipart_source(ctx, wire, allocator)
			if spool < 0 {return {}, {code = .File}, false}
		}
	}
	limits := wire.limits
	left := time.tick_diff(time.tick_now(), ctx.deadline)
	if left <= 0 {
		if spool >= 0 {posix.close(spool)}
		return {}, {code = .Timeout}, false
	}
	if limits.total == 0 {limits.total = transport.default_limits().total}
	limits.total = min(limits.total, left)
	gate := Send_Gate{ctx = ctx, auth = auth, wire = wire, digest = digest, freshness = freshness, paired = paired}
	gate.auth.purpose = auth.point
	gate.auth.point = .Before_Send
	request := transport.Request{
		url = string(url[:n]), method = wire.method, headers = headers, body = source,
		credential = wire.credential, limits = limits, cancel = ctx.cancel,
		admission = {&gate, ongoing}, before_send = {&gate, first_write}, foreground_admission = true,
		stream = stream, stream_user = stream_user,
	}
	response: Response
	failure: transport.Failure
	if wire.sealed_target != nil {
		response, failure = transport.perform_sealed(&session.client, request, wire.sealed_target)
	} else {
		response, failure = transport.perform(&session.client, request)
	}
	if spool >= 0 && posix.close(spool) != .OK {
		failure.code = .File
	}
	return response, failure, gate.entered
}

// The projection owns staging and receives bytes only through the synchronous
// callback. The caller may publish a staged result only after success.
Stream :: http.Stream_Proc

read_stream :: proc(ctx: ^Context, access: Access, wire: ^Wire, stream: Stream, user: rawptr,
                    allocator: mem.Allocator) -> (u64, Category) {
	if wire == nil || wire.method != .GET || wire.file != nil || len(wire.body) != 0 || stream == nil {
		return 0, .Invalid
	}
	checked := wire^
	checked.streamed = true
	digest, valid := wire_digest(&checked)
	if !valid {return 0, .Invalid}
	auth := Authorization{point = .Read, access = access}
	client: Session
	defer transport.client_close(&client.client)
	reply, failure, sent := exchange(ctx, auth, &checked, digest, allocator, &client, nil, stream, user)
	defer transport.response_destroy(&reply)
	if !sent {return 0, .Unsent}
	if failure.code != .None || reply.status != 200 {return 0, .Partial}
	auth.point = .Publish
	if !allowed(ctx, auth) {return 0, .Denied}
	return reply.count, .Complete
}

read_pages :: proc(ctx: ^Context, access: Access, start: string, bounds: Read_Bounds,
                   build: Build_Page, decode: Decode_Page, allocator: mem.Allocator) -> (Outcome, u64) {
	out: Outcome
	auth := Authorization{point = .Read, access = access}
	if build == nil || decode == nil || bounds.pages <= 0 || bounds.pages > 10_000 ||
	   bounds.bytes == 0 || bounds.cursor_bytes < 1 || bounds.cursor_bytes > MAX_CONTINUATION ||
	   !valid_cursor(start, bounds.cursor_bytes) {out.category = .Invalid; return out, 0}
	if !allowed(ctx, auth) {out.category = .Denied; return out, 0}
	pager: transport.Pager
	transport.pager_open(&pager, bounds.pages, bounds.bytes, allocator)
	defer transport.pager_close(&pager)
	if !transport.pager_seed(&pager, start) {out.category = .Unsent; return out, 0}
	items: u64
	cursor, err := strings_clone(start, allocator)
	if err != nil {out.category = .Unsent; return out, 0}
	defer delete(cursor, allocator)
	for {
		next, page, size, result := fetch_page(ctx, auth, cursor, bounds, bounds.bytes - pager.bytes, build, decode, allocator)
		if result != .Complete {
			out.category = result if out.confirmed == 0 else .Partial
			return out, items
		}
		delete(cursor, allocator)
		cursor = next
		if page.items > max(u64) - items || (bounds.items != 0 && page.items > bounds.items - items) {
			out.category = .Partial
			return out, items
		}
		step := transport.pager_advance(&pager, cursor, size)
		if step == .Cycle || step == .Memory {
			out.category = .Partial
			return out, items
		}
		auth.point = .Publish
		if !allowed(ctx, auth) {out.category = .Denied; return out, items}
		auth.point = .Read
		out.confirmed += 1
		items += page.items
		out.continuation_len = u16(copy(out.continuation[:], cursor))
		if step == .Limit || page.partial {
			out.category = .Partial
			return out, items
		}
		if step == .Done {out.category = .Complete; return out, items}
	}
}

@(private)
strings_clone :: proc(value: string, allocator: mem.Allocator) -> (string, mem.Allocator_Error) {
	bytes, err := make([]u8, len(value), allocator)
	if err != nil {return "", err}
	copy(bytes, value)
	return string(bytes), nil
}

@(private)
valid_cursor :: proc(cursor: string, limit: int) -> bool {
	if len(cursor) > limit || !utf8.valid_string(cursor) {return false}
	for byte in transmute([]u8)cursor {if byte < 32 || byte == 127 {return false}}
	return true
}

@(private)
fetch_page :: proc(ctx: ^Context, auth: Authorization, cursor: string, bounds: Read_Bounds, remaining: u64,
                   build: Build_Page, decode: Decode_Page, allocator: mem.Allocator) -> (string, Page, u64, Category) {
	if remaining == 0 {return "", {}, 0, .Partial}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if !allowed(ctx, auth) {return "", {}, 0, .Denied}
	wire, built := build(ctx.user, cursor, scratch)
	if !built || wire.file != nil || !read_method(wire.method) {return "", {}, 0, .Invalid}
	if wire.limits.body == 0 {wire.limits.body = transport.default_limits().body}
	wire.limits.body = min(wire.limits.body, remaining)
	digest, valid := wire_digest(&wire)
	if !valid {return "", {}, 0, .Invalid}
	client: Session
	defer transport.client_close(&client.client)
	reply, failure, sent := exchange_retry(ctx, auth, &wire, digest, allocator, &client)
	defer transport.response_destroy(&reply)
	if !sent {return "", {}, 0, .Unsent}
	if failure.code != .None || reply.status < 200 || reply.status >= 300 {return "", {}, 0, .Partial}
	if !allowed(ctx, auth) {return "", {}, 0, .Denied}
	page, ok := decode(ctx.user, &reply, scratch)
	if !ok || !valid_cursor(page.next, bounds.cursor_bytes) {return "", {}, 0, .Partial}
	next, err := strings_clone(page.next, allocator)
	if err != nil {return "", {}, 0, .Partial}
	page.next = ""
	return next, page, u64(len(reply.body)), .Complete
}

@(private)
read_method :: proc(method: Method) -> bool {
	// POST reports are validated and granted by the family's typed reader.
	return method == .GET || method == .HEAD || method == .POST
}

@(private)
exchange_retry :: proc(ctx: ^Context, auth: Authorization, wire: ^Wire, digest: Digest,
                       allocator: mem.Allocator, client: ^Session, freshness: ^Record = nil) -> (Response, transport.Failure, bool) {
	writes := auth.point == .Apply
	attempts := max(1, int(wire.transient_attempts))
	if attempts > 1 && auth.access.family != .TikTok_Business &&
	   !(auth.access.family == .Meta_Marketing && !writes && wire.method == .GET) {
		return {}, {code = .Invalid_Request}, false
	}
	for attempt in 1 ..= attempts {
		reply, failure, sent := exchange(ctx, auth, wire, digest, allocator, client, freshness)
		network_transient := failure.code == .Connect || failure.code == .Resolution
		retry := network_transient && !sent
		if !writes {
			retry = network_transient || failure.code == .Timeout || failure.code == .Io ||
				reply.status == 429 || (reply.status >= 500 && reply.status <= 599) ||
				(auth.access.family == .TikTok_Business && reply.status == 408)
		}
		if attempt == attempts || !retry {return reply, failure, sent}
		transport.response_destroy(&reply)
		transport.client_close(&client.client)
		if !wait_live(ctx, time.Duration(attempt)*200*time.Millisecond) {
			return {}, {code = .Cancelled}, sent
		}
	}
	return {}, {code = .Invalid_Request}, false
}
