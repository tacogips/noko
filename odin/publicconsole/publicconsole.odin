// Package publicconsole holds the pure decisions of the console queries of
// `noko serve --graphql-public`. It does no IO and imports no transport, store
// or GraphQL engine package.
// See docs/migration/noko-legacy-graphql-public-console.md.
package publicconsole

import cv "../consoleview"

// The one failure reply after the store gate. It never carries data, a path or a
// store message.
UNAVAILABLE_REPLY :: `{"data":null,"errors":[{"message":"console unavailable","extensions":{"code":"CONSOLE_UNAVAILABLE"}}]}`

// A run store holds no wall clock, so a confirmed run reports this fixed time.
UNKNOWN_UPDATE_TIME :: "1970-01-01T00:00:00Z"

Class :: enum u8 {
	Ok,
	Unauthenticated,
	Console_Unavailable,
}

Query :: enum u8 {
	Instances,
	Instance,
	Overview,
}

// The launch opt-ins the console roots need together.
Grant_State :: struct {
	composite, console, store: bool,
}

published :: proc "contextless" (g: Grant_State) -> bool {
	return g.composite && g.console && g.store
}

Caller :: struct {
	authenticated, read_scope, live: bool,
}

// What the dispatcher's store entry establishes at once.
ENTERED :: Caller{true, true, true}

// Whether a request may reach the store at all.
admit :: proc "contextless" (g: Grant_State, c: Caller) -> Class {
	if !c.authenticated || !c.read_scope || !c.live || !published(g) { return .Unauthenticated }
	return .Ok
}

// What the reads of one admitted query established.
Read_Facts :: struct {
	query:        Query,
	sources:      int, // granted overview workflows
	store_ok:     bool, // the store answered with a complete list
	max_revision: u64,
	runs_ok:      bool, // every granted run is confirmed and current
}

// A list is complete or it fails.
list_complete :: proc "contextless" (answered, has_more: bool) -> bool {
	return answered && !has_more
}

// The snapshot revision is the largest row revision, zero for no rows.
latest :: proc "contextless" (seen, row: u64) -> u64 {
	return max(seen, row)
}

revision_of :: proc "contextless" (max_revision: u64) -> (i64, bool) {
	if max_revision > u64(cv.MAX_REVISION) { return 0, false }
	return i64(max_revision), true
}

// An overview without a granted source would be an invented empty list.
overview_ready :: proc "contextless" (query: Query, sources: int) -> bool {
	return query != .Overview || sources > 0
}

classify :: proc "contextless" (entry: Class, f: Read_Facts) -> Class {
	if entry != .Ok { return entry }
	_, bounded := revision_of(f.max_revision)
	if !overview_ready(f.query, f.sources) || !f.store_ok || !bounded { return .Console_Unavailable }
	if f.query == .Overview && !f.runs_ok { return .Console_Unavailable }
	return .Ok
}

// Every stored row is shown. The launch inventory bound of the workflow console
// does not apply here.
shown :: proc "contextless" (total: int) -> int {
	return total
}

// The instance row a run assignment is bound to.
Pin :: struct {
	revision:                     u64,
	workflow:                     string,
	plan_revision, plan_instance: [32]u8,
}

// A run is current while its row is unchanged and its journal still belongs to
// the definition the row is bound to.
run_current :: proc "contextless" (pinned, live: Pin, definition: [32]u8) -> bool {
	return pinned.revision == live.revision && pinned.workflow == live.workflow &&
		pinned.plan_revision == live.plan_revision && pinned.plan_instance == live.plan_instance &&
		definition == pinned.plan_revision
}
