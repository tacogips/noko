#+build darwin
package main

import "base:runtime"
import "core:mem"
import "core:sys/posix"
import q "../../agentquota"
import lw "../../localweb"
import "../../quotacli"
import qq "../../quotaquery"
import local "../../quotaquery/local"
import "../../webcli"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
QUOTA_FIELD :: "subscriptionUsage"
@(private = "file")
QUOTA_SAMPLE_BYTES :: 4096
@(private = "file")
QUOTA_VALUE_BYTES :: 8192

// Only the quota adapter has this context. The profile borrows the CLI request
// for the entire serve call. The catalog and table storage are owned here.
@(private = "file")
Web_Quota :: struct {
	table: local.Table,
	profile: string,
}

@(private = "file")
web_quota_start_check :: proc(_: rawptr) -> q.Code {
	return .Cancelled if webhost.serve_stopping() else .Ok
}

@(private = "file")
web_quota_open :: proc(profile, profile_dir: string, fd: i32, allocator: mem.Allocator) -> (webhost.Graphql, webcli.Quota_Mount) {
	// The factory owns fd even if allocating the stable table fails.
	web, err := new(Web_Quota, allocator)
	if err != nil || web == nil {
		closed := posix.close(posix.FD(fd))
		return {}, .Refused if closed == .OK else .Cleanup_Failed
	}
	web.profile = profile
	options := local.Open_Options{
		mode = .Serve, audience = profile, profile_dir = profile_dir, fd = fd,
		attempt = {check = web_quota_start_check},
	}
	if code := local.open(&web.table, options, allocator); code != .Ok {
		free(web, allocator)
		return {}, .Cleanup_Failed if code == .Cleanup_Failed else .Refused
	}
	return {
		handle = web_quota_answer, limit = web_quota_limit, close_checked = web_quota_close,
		ctx = web, config = {profile = profile}, process_read = true,
	}, .Opened
}

@(private = "file")
web_quota_close :: proc(ctx: rawptr, allocator: mem.Allocator) -> bool {
	web := (^Web_Quota)(ctx)
	// The serving thread has stopped dispatching and supervise joined any
	// worker before the callback returned.
	local.stop(&web.table)
	code := local.close(&web.table)
	free(web, allocator)
	return code == .Ok
}

@(private = "file")
web_quota_limit :: proc() -> int {
	return instance_limits().body_bytes
}

@(init)
web_quota_install :: proc "contextless" () {
	webcli.graphql_quota_install(web_quota_open)
}

@(private = "file")
Web_Quota_Call :: struct {
	web: ^Web_Quota,
	request: ^webhost.Graphql_Request,
	frozen: webhost.Graphql_Request,
	entry: lw.Graphql_Attempt,
	principal: u8,
	allocator: mem.Allocator,
	attempt: local.Attempt,
	sizing, sized, entered: bool,
	failure: q.Code,
	selector: qq.Selector,
	poll: qq.Poll,
	outcome: q.Outcome,
	candidate: qq.Result,
	storage: Quota_Graphql_Storage,
}

// The transport retains a private immutable body, publication guard and
// attempt on the owner thread for the whole call. Neither pass lends those
// values to the acquisition worker.
@(private = "file")
web_quota_check :: proc(ctx: rawptr) -> q.Code {
	call := (^Web_Quota_Call)(ctx)
	a, b := call.request, &call.frozen
	if a.attempt != b.attempt || a.attempt^ != call.entry ||
	   a.ctx != b.ctx || a.profile != b.profile || a.port != b.port ||
	   a.services != b.services || a.grants != b.grants || a.process_read != b.process_read ||
	   a.live != b.live || a.live_ctx != b.live_ctx || a.check != b.check || a.check_ctx != b.check_ctx ||
	   len(a.body) != len(b.body) || raw_data(a.body) != raw_data(b.body) {return .Superseded}
	switch b.check(b.check_ctx) {
	case .Live: return .Ok
	case .Stop, .Peer: return .Cancelled
	case .Deadline: return .Timeout
	case .Stale: return .Superseded
	}
	return .Invalid
}

@(private = "file")
web_quota_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, _: gql.Value) -> gql.Decision {
	call := (^Web_Quota_Call)(host)
	read := lw.graphql_allows(call.frozen.grants.scope, .Read, false, false, call.frozen.process_read)
	return .Allow if principal == &call.principal && kind == .Query && field == QUOTA_FIELD && read else .Deny
}

// A valid selector plus the fixed protocol uniquely encodes the coerced
// operands. Store it by value so nothing borrows the sizing pass arena.
@(private = "file")
web_quota_selector :: proc(args: gql.Value) -> (qq.Selector, q.Code) {
	profile, _ := gql.value_get(args, "profile")
	vendor, _ := gql.value_get(args, "vendor")
	source, _ := gql.value_get(args, "source")
	protocol, _ := gql.value_get(args, "protocolVersion")
	if profile.kind != .String || vendor.kind != .String || source.kind != .String || protocol.kind != .String ||
	   !qq.known_vendor(vendor.s) {return {}, .Invalid}
	if protocol.s != qq.PROTOCOL_VERSION {return {}, .Unsupported}
	return qq.selector(profile.s, qq.vendor_route(vendor.s), qq.source_of(source.s))
}

@(private = "file")
web_quota_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, _: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	call := (^Web_Quota_Call)(host)
	if web_quota_authorize(host, principal, kind, field, args) != .Allow {return {}, .Failed}
	selector, selection := web_quota_selector(args)
	if call.sizing {
		call.sized, call.selector, call.failure = true, selector, selection
		value, ok := graphql_value(quota_sizing_view(), &call.storage)
		return value, .None if ok else .Failed
	}

	if !call.sized || selection != .Ok || selector != call.selector {return {}, .Failed}
	if code := web_quota_check(call); code != .Ok {
		call.failure = code
		return {}, .Failed
	}
	if !lw.graphql_read(call.frozen.attempt, call.frozen.process_read) {return {}, .Failed}
	call.entry.reads = 1
	// The engine arena stays on this thread. The worker receives an explicit
	// thread-safe heap allocator.
	context.allocator = call.allocator
	table := &call.web.table
	call.poll, call.failure = local.begin(table, selector, "", call.attempt)
	if call.failure != .Ok {return {}, .Failed}
	call.entered = true
	call.outcome = local.supervise(table, call.poll, call.attempt, runtime.heap_allocator())
	call.candidate = local.prepare(table, call.poll, call.outcome)
	call.failure = call.candidate.code
	if call.failure != .Ok {return {}, .Failed}
	view, ok := qq.view(call.candidate)
	if !ok {
		call.failure = .Malformed
		return {}, .Failed
	}
	value, encoded := graphql_value(view, &call.storage)
	return value, .None if encoded else .Failed
}

@(private = "file")
web_quota_error :: proc(code: q.Code, limits: gql.Limits, allocator: mem.Allocator) -> ([]u8, bool) {
	PREFIX :: `{"data":null,"errors":[{"message":"Subscription quota query failed","extensions":{"code":"RESOLVER","reason":"`
	SUFFIX :: `"}}]}`
	reason := quotacli.code_name(code)
	size := len(PREFIX) + len(reason) + len(SUFFIX)
	if size > limits.response_bytes {return nil, false}
	body, err := make([]u8, size, allocator)
	if err != nil {return nil, false}
	n := copy(body, PREFIX)
	n += copy(body[n:], reason)
	copy(body[n:], SUFFIX)
	return body, true
}

@(private = "file")
web_quota_answer :: proc(request: ^webhost.Graphql_Request, allocator: mem.Allocator) -> ([]u8, bool) {
	return web_quota_execute(request, instance_limits(), allocator)
}

@(private = "file")
web_quota_execute :: proc(request: ^webhost.Graphql_Request, limits: gql.Limits, allocator: mem.Allocator) -> ([]u8, bool) {
	if request == nil || request.ctx == nil || !request.process_read || request.attempt == nil ||
	   request.attempt.phase != .Dispatched || request.attempt.reads != 0 ||
	   request.attempt.slots != 0 || request.attempt.writes != 0 ||
	   request.attempt.received != u64(len(request.body)) || request.check == nil || request.remaining_ms == 0 {
		return nil, false
	}
	web := (^Web_Quota)(request.ctx)
	if web.profile != request.profile {return nil, false}
	now, clock_ok := local.monotonic_ms()
	if !clock_ok || now > max(u64) - request.remaining_ms {return web_quota_error(.Clock_Error, limits, allocator)}
	call := Web_Quota_Call{
		web = web, request = request, frozen = request^, entry = request.attempt^,
		sizing = true, allocator = allocator,
	}
	// lifetime: the synchronous local observer borrows this call frame until
	// supervise joins. The callback runs only on the serving thread.
	call.attempt = {ctx = &call, check = web_quota_check, deadline_ms = now + request.remaining_ms}
	if web_quota_check(&call) != .Ok {return nil, false}
	defer if call.entered {_ = local.cancel(&web.table, call.poll)}

	arguments := [?]gql.Input_Field{
		{name = "profile", type = gql.ty_nn("String")},
		{name = "vendor", type = gql.ty_nn("String")},
		{name = "source", type = gql.ty_nn("String")},
		{name = "protocolVersion", type = gql.ty("String"), default = gql.v_str(qq.PROTOCOL_VERSION), has_default = true},
	}
	roots := [1]gql.Root{{name = QUOTA_FIELD, args = arguments[:], result = gql.ty_nn("JSON"), resolve = web_quota_resolve}}
	mounted, mount_err := gql.mount({queries = roots[:]}, web_quota_authorize, &call, limits)
	if mount_err != .None {return nil, false}
	principal := &call.principal
	sized, size_err := gql.execute_single_json(&mounted, principal, call.frozen.body, limits, allocator)
	if size_err != .None {return nil, false}
	if !call.sized {
		if sized.outcome == .Rejected && len(sized.body) > 0 {return sized.body, true}
		gql.destroy_response(&sized, allocator)
		return nil, false
	}
	sizing_ok := sized.outcome == .Data && len(sized.body) > 0 && len(sized.body) <= QUOTA_SAMPLE_BYTES
	gql.destroy_response(&sized, allocator)
	// The widest full response fits inside even the smaller sample ceiling.
	if !sizing_ok {return nil, false}
	if call.failure != .Ok {return web_quota_error(call.failure, limits, allocator)}

	call.sizing = false
	reply, exec_err := gql.execute_single_json(&mounted, principal, call.frozen.body, limits, allocator)
	if exec_err != .None {return nil, false}
	defer {
		if reply.body != nil {
			mem.zero_explicit(raw_data(reply.body), len(reply.body))
			gql.destroy_response(&reply, allocator)
		}
	}
	if call.failure != .Ok {return web_quota_error(call.failure, limits, allocator)}
	if !call.entered || reply.outcome != .Data || len(reply.body) == 0 ||
	   len(reply.body) > QUOTA_VALUE_BYTES + len(`{"data":{"subscriptionUsage":}}`) {return nil, false}

	published := local.publish(&web.table, call.poll, call.outcome, call.attempt)
	if published.code != .Ok {return web_quota_error(published.code, limits, allocator)}
	if published != call.candidate {return web_quota_error(.Mismatched_Response, limits, allocator)}
	if code := local.validate(&web.table, call.poll, call.attempt); code != .Ok {
		return web_quota_error(code, limits, allocator)
	}
	body := reply.body
	reply.body = nil
	call.entered = false
	return body, true
}
