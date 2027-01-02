package localweb

// Decisions of the local GraphQL mount and its one-shot probe. Pure: the host
// supplies checked facts and owns every socket and store effect. The key
// invariant is proved in proofs/Graphql.lean. See
// docs/migration/noko-graphql-host-and-probe.md.

GRAPHQL_TARGET :: "/graphql"

@(private)
GRAPHQL_PATH :: "graphql"
@(private)
BEARER_PREFIX_BYTES :: len("bearer ")

// Whether the request names the reserved GraphQL path, and whether its raw
// target is exactly GRAPHQL_TARGET. A query or an escaped alias claims the path
// without being canonical.
graphql_target :: proc(target: string, scratch: []u8) -> (claimed, canonical: bool) {
	joined, _, ok := write_path(target, scratch)
	if !ok || joined != GRAPHQL_PATH {return false, false}
	return true, target == GRAPHQL_TARGET
}

// The mount's own gates, applied after admit, which already settled method,
// peer, Host, duplicates and every browser header. JSON is required from every
// client, a named profile must be the served one, and the launch bearer is the
// only authority.
graphql_admit :: proc(headers: []Header, profile, bearer: string) -> Reject {
	content_type, _, type_ok := one(headers, "content-type")
	if !type_ok || !json_media(content_type) {return .Media_Type}
	named, has_named, named_ok := one(headers, "x-noko-profile")
	old, has_old, old_ok := one(headers, "x-riela-profile")
	if !named_ok || !old_ok || (has_named && named != profile) || (has_old && old != profile) {
		return .Invalid_Profile
	}
	authorization, present, once := one(headers, "authorization")
	if !once || !present || !bearer_ok(authorization) || !same_secret(authorization[BEARER_PREFIX_BYTES:], bearer) {
		return .Invalid_Bearer
	}
	return .None
}

// The smaller of the route limit and the engine limit.
graphql_cap :: proc(engine: int) -> u64 {
	return min(u64(max(engine, 0)), u64(GRAPHQL_BODY_MAX))
}

Graphql_Phase :: enum u8 {
	Start,
	Receiving, // host: admitted, the body is incomplete or undispatched
	Dispatched, // host: the engine may run
	Sending, // probe: the request went to a validated loopback record
	Succeeded, // probe: the reply matched
	Refused, // absorbing
}

Graphql_Refusal :: enum u8 {
	None,
	Admission,
	Too_Large,
	Incomplete,
	Stale,
	Unsafe_Target,
	Bad_Reply,
}

// Authority of one public request. The order is the implication order, so a
// wider scope satisfies every narrower requirement.
Graphql_Scope :: enum u8 {
	Read,
	Operate,
	Admin,
}

// Composite read entries of one attempt.
GRAPHQL_READ_SLOTS :: 16

// One attempt of either side. The zero value is a fresh attempt.
Graphql_Attempt :: struct {
	phase:         Graphql_Phase,
	refusal:       Graphql_Refusal,
	cap, received: u64,
	reads:         u8, // the one entry of the single-root profile
	slots:         u8, // composite read slots issued
	used:          u8, // composite read slots consumed
	writes:        u8, // composite write decisions, at most one
	binding:       u64, // the target of the outstanding slot
}

@(private)
graphql_refuse :: proc(a: ^Graphql_Attempt, why: Graphql_Refusal) -> bool {
	a.phase, a.refusal = .Refused, why
	return false
}

// Settle head authority and the announced length before any Continue or
// allocation. Every transition returns whether it was accepted.
graphql_head :: proc(a: ^Graphql_Attempt, admitted: bool, announced, cap: u64) -> bool {
	if a.phase != .Start {return false}
	if !admitted {return graphql_refuse(a, .Admission)}
	if announced > cap {return graphql_refuse(a, .Too_Large)}
	a.phase, a.cap = .Receiving, cap
	return true
}

graphql_receive :: proc(a: ^Graphql_Attempt, incoming: u64) -> bool {
	if a.phase != .Receiving {return false}
	if !append_fits(a.received, incoming, a.cap) {return graphql_refuse(a, .Too_Large)}
	a.received += incoming
	return true
}

// complete says the whole framed body arrived. live says this process still
// owns the published discovery record.
graphql_dispatch :: proc(a: ^Graphql_Attempt, complete, live: bool) -> bool {
	if a.phase != .Receiving {return false}
	if !complete {return graphql_refuse(a, .Incomplete)}
	if !live {return graphql_refuse(a, .Stale)}
	a.phase = .Dispatched
	return true
}

// The only permission to enter the store. A refusal here changes nothing.
graphql_read :: proc(a: ^Graphql_Attempt, granted: bool) -> bool {
	if a.phase != .Dispatched || !granted || a.reads != 0 || a.slots != 0 || a.writes != 0 {return false}
	a.reads = 1
	return true
}

// Whether one field may run. Every field needs its own resource grant and a
// mutation also needs the separate write grant and at least Operate.
graphql_allows :: proc "contextless" (have, need: Graphql_Scope, mutation, write_grant, resource: bool) -> bool {
	return resource && have >= need && (!mutation || (need >= .Operate && write_grant))
}

// The frozen launch authority of one public field. A grant names the one field
// it was issued for and never raises the scope of the request principal.
Graphql_Authority :: struct {
	field: string,
	scope: Graphql_Scope,
	write: bool,
}

// Whether a field may run under its own grant.
graphql_authority_allows :: proc "contextless" (g: Graphql_Authority, field: string, need: Graphql_Scope, mutation, resource: bool) -> bool {
	return g.field == field && graphql_allows(g.scope, need, mutation, g.write, resource)
}

// Reserve the next read slot for one included field. Only one slot is
// outstanding at a time and a composite attempt never mixes effects.
graphql_slot_issue :: proc(a: ^Graphql_Attempt, allowed, live: bool, binding: u64) -> bool {
	if a.phase != .Dispatched || !allowed || !live || a.reads != 0 || a.writes != 0 ||
	   a.slots != a.used || a.slots >= GRAPHQL_READ_SLOTS {
		return false
	}
	a.slots += 1
	a.binding = binding
	return true
}

// Spend the outstanding slot immediately before the native read.
graphql_slot_consume :: proc(a: ^Graphql_Attempt, slot: u8, live: bool, binding: u64) -> bool {
	if a.phase != .Dispatched || !live || a.slots == a.used || slot != a.used || binding != a.binding {
		return false
	}
	a.used += 1
	return true
}

// The one write of an attempt. sized says a complete sizing pass succeeded and
// matches says the executing field is exactly the sized one.
graphql_write :: proc(a: ^Graphql_Attempt, scope: Graphql_Scope, write_grant, resource, sized, matches, live: bool) -> bool {
	if a.phase != .Dispatched || !graphql_allows(scope, .Operate, true, write_grant, resource) ||
	   !sized || !matches || !live || a.reads != 0 || a.slots != 0 || a.writes != 0 {
		return false
	}
	a.writes = 1
	return true
}

graphql_send :: proc(a: ^Graphql_Attempt, loopback: bool) -> bool {
	if a.phase != .Start {return false}
	if !loopback {return graphql_refuse(a, .Unsafe_Target)}
	a.phase = .Sending
	return true
}

graphql_reply :: proc(a: ^Graphql_Attempt, valid: bool) -> bool {
	if a.phase != .Sending {return false}
	if !valid {return graphql_refuse(a, .Bad_Reply)}
	a.phase = .Succeeded
	return true
}
