package runstore

import rs "../runstate"

// Narrow checked read of the private owner and cursor guards. A host that
// publishes an external effect calls this at its last boundary with the
// real PID. It acquires no lock, changes no state and never grants a cursor.
cursor_current :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, stamp: Stamp, head: ^rs.Workspace) -> bool {
	return cursor_valid(owner, token, pid, stamp, head)
}
