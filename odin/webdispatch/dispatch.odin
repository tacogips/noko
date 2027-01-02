package webdispatch

// One request over the frozen mount. The engine alone parses, validates,
// selects, coerces and encodes. Queries execute once. A mutation is first sized
// without any effect and then executed once by a second engine run over the
// identical envelope. Every store entry spends one decision of odin/localweb.

import "core:hash"
import "core:mem"
import "core:strconv"
import "core:strings"
import lw "../localweb"
import gql "../../vendor/odin-graphql/graphql"

INDETERMINATE_REPLY :: `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER","reason":"Indeterminate"}}]}`

// Whether the publication that admitted the request is still current.
Live_Proc :: #type proc(ctx: rawptr) -> bool

// Facts the transport established for one request. All are borrowed.
Admission :: struct {
	attempt:     ^lw.Graphql_Attempt,
	scope:       lw.Graphql_Scope,
	write_grant: bool,
	live:        Live_Proc,
	live_ctx:    rawptr,
}

@(private)
Field :: struct {
	open, entered: bool,
	name:          string, // canonical, borrowed for the call
	kind:          gql.Op_Kind,
	entry:         Entry,
	binding:       u64,
	matches:       bool,
}

// The opaque principal of one request.
Request :: struct {
	owner:     ^Dispatcher,
	admission: Admission,
	allocator: mem.Allocator,
	writing:   bool, // the second engine run of a mutation
	sized:     bool,
	mutations: int, // included mutation fields seen by this run
	record:    string, // the sized mutation field, owned
	field:     Field,
	failed:    bool,
	failure:   gql.Response, // owned, replaces the engine reply
}

@(private)
live_request :: proc(principal: rawptr) -> ^Request {
	request := cast(^Request)principal
	if request == nil || request.owner == nil || request.owner.active != request { return nil }
	return request
}

// True while a mutation is being sized. The resolver must touch nothing and
// return its largest possible value.
sizing :: proc(principal: rawptr) -> bool {
	request := live_request(principal)
	return request != nil && request.field.open && request.field.kind == .Mutation && !request.writing
}

// The only permission to enter a native service. Call it after decoding and
// immediately before the native call. A refusal spends nothing.
enter :: proc(principal: rawptr) -> bool {
	request := live_request(principal)
	if request == nil || !request.field.open || request.field.entered { return false }
	d, f, a := request.owner, &request.field, request.admission
	granted := f.entry.granted(d.contexts[f.entry.domain])
	live := a.live(a.live_ctx)
	scope, write_grant := held(request, f.entry)
	ok := false
	if f.kind == .Mutation {
		ok = entry_allows(request, f.entry, f.name, .Mutation, granted) &&
			lw.graphql_write(a.attempt, scope, write_grant, granted, request.sized, f.matches, live)
	} else {
		allowed := entry_allows(request, f.entry, f.name, .Query, granted)
		slot := a.attempt.slots
		ok = lw.graphql_slot_issue(a.attempt, allowed, live, f.binding) &&
			lw.graphql_slot_consume(a.attempt, slot, live, f.binding)
	}
	f.entered = ok
	return ok
}

// The allocator of a failure reply passed to `fail`.
failure_allocator :: proc(principal: rawptr) -> mem.Allocator {
	request := live_request(principal)
	return request.allocator if request != nil else mem.nil_allocator()
}

// Replace the reply with a domain failure that carries no data. The first one
// wins. The dispatcher owns response afterwards.
fail :: proc(principal: rawptr, response: gql.Response) {
	response := response
	request := live_request(principal)
	if request == nil { return }
	if request.failed {
		gql.destroy_response(&response, request.allocator)
		return
	}
	request.failed, request.failure = true, response
}

// A canonical spelling of one coerced value, complete and unambiguous.
@(private)
spell :: proc(b: ^strings.Builder, v: gql.Value) {
	number: [32]u8
	strings.write_byte(b, u8('A') + u8(v.kind))
	#partial switch v.kind {
	case .Bool: strings.write_byte(b, '1' if v.b else '0')
	case .Int: strings.write_string(b, strconv.write_int(number[:], v.i, 10))
	case .Float: strings.write_string(b, strconv.write_uint(number[:], transmute(u64)v.f, 16))
	case .String, .Enum:
		strings.write_string(b, strconv.write_int(number[:], i64(len(v.s)), 10))
		strings.write_byte(b, ':')
		strings.write_string(b, v.s)
	case .List:
		strings.write_byte(b, '[')
		for item in v.items { spell(b, item) }
		strings.write_byte(b, ']')
	case .Object:
		strings.write_byte(b, '{')
		for field in v.fields {
			spell(b, gql.v_str(field.name))
			spell(b, field.value)
		}
		strings.write_byte(b, '}')
	}
}

@(private)
find_entry :: proc(d: ^Dispatcher, kind: gql.Op_Kind, field: string) -> (Entry, bool) {
	table := &d.tables[kind]
	for root, i in table.roots[:table.count] {
		if root.name == field { return table.entries[i], true }
	}
	return {}, false
}

// The scope and write permission that apply to one field.
@(private)
held :: proc(request: ^Request, entry: Entry) -> (lw.Graphql_Scope, bool) {
	if own, present := entry.authority.?; present { return own.scope, own.write }
	return request.admission.scope, request.admission.write_grant
}

@(private)
entry_allows :: proc(request: ^Request, entry: Entry, field: string, kind: gql.Op_Kind, granted: bool) -> bool {
	if own, present := entry.authority.?; present {
		return lw.graphql_authority_allows(own, field, entry.scope, kind == .Mutation, granted)
	}
	a := request.admission
	return lw.graphql_allows(a.scope, entry.scope, kind == .Mutation, a.write_grant, granted)
}

@(private)
field_allowed :: proc(request: ^Request, entry: Entry, field: string, kind: gql.Op_Kind) -> bool {
	return entry_allows(request, entry, field, kind, entry.granted(request.owner.contexts[entry.domain]))
}

// Every planned field of every operation is checked here. Nothing is spent.
@(private)
dispatch_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	request := live_request(principal)
	if request == nil || rawptr(request.owner) != host { return .Deny }
	entry, found := find_entry(request.owner, kind, field)
	return .Allow if found && field_allowed(request, entry, field, kind) else .Deny
}

// Route by kind and canonical field name, never by alias.
@(private)
dispatch_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	request := live_request(principal)
	if request == nil || rawptr(request.owner) != host || request.field.open { return {}, .Failed }
	d := request.owner
	entry, found := find_entry(d, kind, field)
	if !found || !field_allowed(request, entry, field, kind) || !request.admission.live(request.admission.live_ctx) {
		return {}, .Failed
	}
	b := strings.builder_make(arena)
	spell(&b, gql.v_str(field))
	spell(&b, args)
	spelled := strings.to_string(b)
	matches := false
	if kind == .Mutation {
		request.mutations += 1
		if request.mutations > 1 { return {}, .Failed }
		if request.writing {
			matches = spelled == request.record
		} else {
			record, err := strings.clone(spelled, request.allocator)
			if err != nil { return {}, .Failed }
			request.record = record
		}
	}
	request.field = {open = true, name = field, kind = kind, entry = entry, binding = hash.fnv64a(transmute([]u8)spelled), matches = matches}
	defer request.field = {}
	return entry.resolve(d.contexts[entry.domain], principal, kind, field, args, arena)
}

@(private)
indeterminate :: proc(allocator: mem.Allocator) -> (gql.Response, bool) {
	body, err := make([]u8, len(INDETERMINATE_REPLY), allocator)
	if err != nil { return {}, false }
	copy(body, INDETERMINATE_REPLY)
	return {body = body, outcome = .Failed, code = .Resolver}, true
}

// Answer one admitted request. The caller owns the reply. ok is false only when
// no reply could be built before any effect.
execute :: proc(d: ^Dispatcher, admission: Admission, body: []u8, allocator: mem.Allocator) -> (response: gql.Response, ok: bool) {
	if d == nil || !d.frozen || d.active != nil || admission.attempt == nil || admission.live == nil {
		return {}, false
	}
	request, err := new(Request, allocator)
	if err != nil || request == nil { return {}, false }
	written := admission.attempt.writes
	request.owner, request.admission, request.allocator = d, admission, allocator
	d.active = request
	defer {
		d.active = nil
		delete(request.record, allocator)
		free(request, allocator)
	}
	first, first_err := gql.execute_json_with_result_depths(&d.server, rawptr(request), body, d.limits, allocator)
	if request.failed {
		gql.destroy_response(&first, allocator)
		return request.failure, true
	}
	if first_err != .None { return {}, false }
	if request.mutations != 1 || first.outcome != .Data { return first, true }
	// Sizing output is never published.
	gql.destroy_response(&first, allocator)
	request.writing, request.sized, request.mutations = true, true, 0
	second, second_err := gql.execute_json_with_result_depths(&d.server, rawptr(request), body, d.limits, allocator)
	if request.failed {
		gql.destroy_response(&second, allocator)
		return request.failure, true
	}
	if second_err == .None && second.outcome == .Data { return second, true }
	// The write may have happened and its answer is lost.
	if admission.attempt.writes != written {
		gql.destroy_response(&second, allocator)
		return indeterminate(allocator)
	}
	return second, second_err == .None
}
