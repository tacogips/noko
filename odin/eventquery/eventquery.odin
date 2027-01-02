package eventquery

// Pure typed decisions for the GraphQL sessionEvents field of the one-shot
// runtime host. No IO, no allocation and no import. The host calls the same
// procedures in authorization, resolution and settlement, and the replay
// package calls them without Darwin, transport or store code.

MAX_AFTER :: 4096
MIN_LIMIT :: 1
MAX_LIMIT :: 64
DEFAULT_LIMIT :: 32
MAX_READS :: 1

Query_Ctx :: struct {
	principal_ok: bool, // exact non-null host principal
	is_query:     bool,
	field_ok:     bool, // underlying root field name is sessionEvents
}

// Signed engine values become unsigned only after the range check.
bounds_ok :: proc "contextless" (after, limit: i64) -> (a, l: u64, ok: bool) {
	if after < 0 || after > MAX_AFTER || limit < MIN_LIMIT || limit > MAX_LIMIT {
		return 0, 0, false
	}
	return u64(after), u64(limit), true
}

// Authorization decision. True only for the host principal, a query, the one
// root and both bounds in range.
admit :: proc "contextless" (q: Query_Ctx, after, limit: i64) -> bool {
	if !q.principal_ok || !q.is_query || !q.field_ok { return false }
	_, _, ok := bounds_ok(after, limit)
	return ok
}

// A read may start only after admission and before any earlier read.
may_read :: proc "contextless" (admitted: bool, reads: int) -> bool {
	return admitted && reads < MAX_READS
}

// A page is published only after a granted, confirmed and fully projected read.
may_publish :: proc "contextless" (granted, confirmed, projected: bool, reads: int) -> bool {
	return granted && confirmed && projected && reads == MAX_READS
}
