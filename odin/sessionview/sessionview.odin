package sessionview

// Pure typed decisions of the read-only session view hosts (R6, see
// docs/migration/noko-graphql-session-views.md). No IO, no allocation and no
// import. The host calls the same procedures in authorization, resolution and
// settlement, and the replay package calls them without Darwin, transport or
// store code.

MAX_READS :: 1

// The one operator grant of a launch.
Grant :: enum u8 {
	None,
	Family,
	Result,
	Progress,
}

// The typed answer of one confirmed snapshot read. Only Ok carries a view.
Code :: enum u8 {
	Ok,
	Missing,
	Corrupt,
	Mixed,
	Stale,
	Unmonitored,
	Policy,
	Unsupported,
	Limit,
	IO,
}

grant_of :: proc "contextless" (name: string) -> Grant {
	switch name {
	case "family": return .Family
	case "result": return .Result
	case "progress": return .Progress
	}
	return .None
}

grant_field :: proc "contextless" (g: Grant) -> string {
	switch g {
	case .Family: return "sessionFamily"
	case .Result: return "sessionResult"
	case .Progress: return "sessionProgress"
	case .None:
	}
	return ""
}

code_name :: proc "contextless" (c: Code) -> string {
	switch c {
	case .Ok: return "OK"
	case .Missing: return "MISSING"
	case .Corrupt: return "CORRUPT"
	case .Mixed: return "MIXED"
	case .Stale: return "STALE"
	case .Unmonitored: return "UNMONITORED"
	case .Policy: return "POLICY"
	case .Unsupported: return "UNSUPPORTED"
	case .Limit: return "LIMIT"
	case .IO: return "IO"
	}
	return "IO"
}

// Result status from the terminal cause name. pending without a terminal,
// succeeded only for the root success and failed for every other terminal.
result_status :: proc "contextless" (terminal: string) -> string {
	if len(terminal) == 0 { return "pending" }
	if terminal == "succeeded" { return "succeeded" }
	return "failed"
}

Query_Ctx :: struct {
	principal_ok: bool, // exact non-null live host principal
	tuple_ok:     bool, // frozen root, run and grant equal the launch tuple
	is_query:     bool,
	args_empty:   bool,
	field:        string, // underlying root field name
}

// Authorization and resolution decision. True only for the host principal, an
// intact tuple, a query, no arguments and exactly the granted field.
admit :: proc "contextless" (g: Grant, q: Query_Ctx) -> bool {
	if g == .None || !q.principal_ok || !q.tuple_ok || !q.is_query || !q.args_empty { return false }
	return q.field == grant_field(g)
}

// A read may start only after admission and before any earlier read.
may_read :: proc "contextless" (admitted: bool, reads: int) -> bool {
	return admitted && reads < MAX_READS
}

Publication :: enum u8 {
	None, // nothing is published, the resolver fails
	Refusal, // envelope with a typed code and a null view
	View, // envelope with code OK and the projected view
}

// The publication decision after the one read. A view needs code Ok, a
// complete projection, a live granted settlement and exactly one read.
publication :: proc "contextless" (granted: bool, code: Code, projected: bool, reads: int) -> Publication {
	if !granted || !projected || reads != MAX_READS { return .None }
	return .View if code == .Ok else .Refusal
}
