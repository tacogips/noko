package modelquery

// Pure typed decisions for the GraphQL sessionModels field of the one-shot
// runtime host. No IO, no allocation and no import. The host calls the same
// procedures in authorization, resolution and settlement, and the replay
// package calls them without Darwin, transport or store code.

MAX_READS :: 1

Query_Ctx :: struct {
	principal_ok: bool, // exact non-null host principal
	is_query:     bool,
	field_ok:     bool, // underlying root field name is sessionModels
	no_args:      bool, // the field takes no arguments
}

// Authorization decision. True only for the host principal, a query, the one
// root and no arguments. Nothing about the run, store or revision is selectable.
admit :: proc "contextless" (q: Query_Ctx) -> bool {
	return q.principal_ok && q.is_query && q.field_ok && q.no_args
}

// A read may start only after admission, on the live identified launch, and
// before any earlier read.
may_read :: proc "contextless" (admitted: bool, reads: int) -> bool {
	return admitted && reads < MAX_READS
}

// An inventory is published only after a granted, successful and fully
// projected read. Failure, skip and denial never publish.
may_publish :: proc "contextless" (granted, read_ok, projected: bool, reads: int) -> bool {
	return granted && read_ok && projected && reads == MAX_READS
}

// Whether a last dispatched choice exists. Zero dispatches map to null.
has_last :: proc "contextless" (dispatches: u64) -> bool {
	return dispatches > 0
}

// Whether a choice index names a member of the sealed snapshot.
member_ok :: proc "contextless" (index, count: int) -> bool {
	return index >= 0 && index < count
}
