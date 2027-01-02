package main

// An outside consumer of the pure decisions. It fails closed with a nonzero
// exit when a decision differs.

import "core:os"
import ss "../../../odin/sessionsnapshot"

main :: proc() {
	q := ss.Query_Ctx{
		principal_ok = true, session_ok = true, reservation_ok = true, owner_ok = true, root_ok = true,
		grant_ok = true, is_query = true, field = ss.FIELD, arg_count = 1, arg_name = ss.ARGUMENT,
		arg_is_string = true, arg = "7",
	}
	if ss.selector_of("gql", "workflow-session") != .Snapshot || ss.selector_of("gql", "sessions") != .None { os.exit(1) }
	if !ss.admit("7", q) || ss.admit("8", q) { os.exit(2) }
	name, known := ss.status_name(.Cancelled)
	if !known || name != "cancelled" { os.exit(3) }
	if !ss.publishes(true, .Confirmed, true, true, 1) || ss.publishes(true, .Confirmed, false, true, 1) { os.exit(4) }
}
