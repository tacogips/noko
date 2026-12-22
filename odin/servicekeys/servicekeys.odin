package servicekeys

// Fixed-width value transitions of managed loopback grants
// (docs/migration/noko-service-key-lifetime.md). Pure: no clock, no entropy, no
// allocation, no store, transport, CLI or provider import. The caller supplies
// every time sample and persists every value it gets back.
//
// Two monotonic facts carry the invariant. The clock floor only rises, and
// revocation is a logical OR. Once floor >= expires or revoked holds for one
// grant, no later admission of it can succeed.

TTL_MIN :: u64(1)
TTL_MAX :: u64(86400)
MAX_RECORDS :: 4096
// Largest second value the store can keep.
TIME_MAX :: u64(max(i64))

Scope :: enum u8 {
	Catalog_Read,
	Catalog_Source,
	Catalog_Author,
	Catalog_Delete,
	Session_Status,
}
Scopes :: bit_set[Scope;u8]

CATALOG_SCOPES :: Scopes{.Catalog_Read, .Catalog_Source, .Catalog_Author, .Catalog_Delete}

Host :: enum u8 {
	None,
	Catalog,
	Runtime,
}

// Instance-wide durable facts.
Ledger :: struct {
	floor:   u64, // highest trusted second ever observed
	highest: u64, // highest claimed serving generation
	host:    Host, // host family of that claim
}

Grant :: struct {
	instance:   [2]u64,
	generation: u64,
	scopes:     Scopes,
	issued:     u64,
	expires:    u64,
	active:     bool,
	revoked:    bool,
}

// The frozen launch selection of one listener.
Mount :: struct {
	instance:   [2]u64,
	generation: u64,
	host:       Host,
	ceiling:    Scopes,
}

Decision :: enum u8 {
	Admit,
	Clock,
	Revoked,
	Pending,
	Not_Yet,
	Expired,
	Fenced,
	Wrong_Instance,
	Wrong_Generation,
	Wrong_Host,
	Scope,
}

scope_name :: proc "contextless" (s: Scope) -> string {
	switch s {
	case .Catalog_Read:
		return "catalog.read"
	case .Catalog_Source:
		return "catalog.source"
	case .Catalog_Author:
		return "catalog.author"
	case .Catalog_Delete:
		return "catalog.delete"
	case .Session_Status:
		return "session.status"
	}
	return ""
}

scope_parse :: proc "contextless" (name: string) -> (Scope, bool) {
	switch name {
	case "catalog.read":
		return .Catalog_Read, true
	case "catalog.source":
		return .Catalog_Source, true
	case "catalog.author":
		return .Catalog_Author, true
	case "catalog.delete":
		return .Catalog_Delete, true
	case "session.status":
		return .Session_Status, true
	}
	return .Catalog_Read, false
}

// The one host family of a supplied set. Empty and mixed sets are refused, and
// source requires read.
scopes_host :: proc "contextless" (s: Scopes) -> (Host, bool) {
	if s == {} {return .None, false}
	if s == {.Session_Status} {return .Runtime, true}
	if !(s <= CATALOG_SCOPES) {return .None, false}
	if .Catalog_Source in s && .Catalog_Read not_in s {return .None, false}
	return .Catalog, true
}

// Fold one clock sample into the floor. service is the launch wall second plus
// elapsed monotonic seconds, or zero outside a running listener. A wall clock
// behind the committed floor is not trusted, and the floor never falls.
observe :: proc "contextless" (floor, wall, service: u64) -> (next: u64, trusted: bool) {
	if wall == 0 || wall > TIME_MAX || service > TIME_MAX {return floor, false}
	return max(floor, wall, service), wall >= floor
}

// A grant may name a future generation or the current matching mount.
issuable :: proc "contextless" (l: Ledger, generation: u64, host: Host) -> bool {
	if generation == 0 || host == .None {return false}
	return generation > l.highest || (generation == l.highest && host == l.host)
}

// A pending grant. l.floor must already hold the current observation.
issue :: proc "contextless" (l: Ledger, instance: [2]u64, generation: u64, scopes: Scopes, ttl: u64) -> (Grant, bool) {
	host, ok := scopes_host(scopes)
	if !ok || ttl < TTL_MIN || ttl > TTL_MAX || l.floor > TIME_MAX - ttl {return {}, false}
	if !issuable(l, generation, host) {return {}, false}
	return Grant{instance = instance, generation = generation, scopes = scopes, issued = l.floor, expires = l.floor + ttl}, true
}

// Pending becomes admitting only after delivery and while still valid.
activate :: proc "contextless" (l: Ledger, g: Grant) -> (Grant, bool) {
	if g.revoked || g.active || l.floor >= g.expires {return g, false}
	host, ok := scopes_host(g.scopes)
	if !ok || !issuable(l, g.generation, host) {return g, false}
	next := g
	next.active = true
	return next, true
}

// Claim a strictly increasing generation for one host family.
claim :: proc "contextless" (l: Ledger, generation: u64, host: Host) -> (Ledger, bool) {
	if host == .None || generation == 0 || generation <= l.highest {return l, false}
	next := l
	next.highest = generation
	next.host = host
	return next, true
}

// Terminal. A repeat fails and nothing clears the flag.
revoke :: proc "contextless" (g: Grant) -> (Grant, bool) {
	if g.revoked {return g, false}
	next := g
	next.revoked = true
	return next, true
}

// Everything except the operation scopes: this identifies a caller.
current :: proc "contextless" (l: Ledger, g: Grant, m: Mount, trusted: bool) -> Decision {
	if !trusted {return .Clock}
	if g.revoked {return .Revoked}
	if !g.active {return .Pending}
	if l.floor < g.issued {return .Not_Yet}
	if l.floor >= g.expires {return .Expired}
	if m.generation == 0 || m.generation != l.highest || m.host != l.host {return .Fenced}
	if g.instance != m.instance {return .Wrong_Instance}
	if g.generation != m.generation {return .Wrong_Generation}
	host, ok := scopes_host(g.scopes)
	if !ok || host != m.host {return .Wrong_Host}
	return .Admit
}

effective :: proc "contextless" (g: Grant, m: Mount) -> Scopes {
	return g.scopes & m.ceiling
}

// The dispatch decision: identity plus every required right of the operation
// inside the intersection of grant and launch scopes.
admit :: proc "contextless" (l: Ledger, g: Grant, m: Mount, trusted: bool, required: Scopes) -> Decision {
	d := current(l, g, m, trusted)
	if d != .Admit {return d}
	if required == {} || !(required <= effective(g, m)) {return .Scope}
	return .Admit
}
