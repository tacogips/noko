package runstore

import rs "../runstate"

// A family cursor reuses the sealed owner, cursor counter and stamp of
// version one. The owner records the embedded parent workspace of the live
// family head, which no singleton workspace can alias. The family revision
// is the stamp revision. A singleton operation on a family image fails at the
// version split before it reads or writes any record.
@(private)
install_family_cursor :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, head: ^rs.Family_Workspace, summary: Summary) -> (Stamp, Reason) {
	if !owner_valid(owner, token, pid) {return {}, .Ownership_Lost}
	invalidate_cursor(owner)
	if head == nil || head.header.root.identity != summary.identity || head.revision != summary.revision || summary.revision == 0 {
		return {}, .Invalid
	}
	if owner.cursor == max(u64) {return {}, .Limit}
	owner.cursor += 1
	stamp := Stamp{generation = token, cursor = owner.cursor, identity = summary.identity, revision = summary.revision, digest = summary.digest}
	owner.active_stamp = stamp
	owner.workspace = &head.parent
	return stamp, .None
}

@(private)
family_cursor_valid :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, stamp: Stamp, head: ^rs.Family_Workspace) -> bool {
	return owner_valid(owner, token, pid) && head != nil && owner.workspace == &head.parent &&
	       stamp == owner.active_stamp && stamp.generation == token && stamp.cursor != 0 &&
	       head.header.root.identity == stamp.identity && head.revision == stamp.revision
}

// The header pins the store directory. A copied or swapped store never matches.
@(private)
family_pins_match_owner :: proc "contextless" (owner: ^Owner, pins: Family_Pins) -> bool {
	return owner != nil && pins.device == owner.root_device && pins.inode == owner.root_inode
}

// The kernel has no family recovery operation. An unsettled dispatched job
// without a confirmed settlement is ambiguous after takeover. The parked
// parent call is a coordinator wait with no worker and survives takeover.
// Reserved entries were never launched and may continue.
family_needs_recovery :: proc(head: ^rs.Family_Workspace) -> bool {
	if head == nil || head.revision == 0 || head.parent.terminal.cause != .None {return false}
	waiting := head.link.phase != .None && head.link.phase != .Consumed
	for i in 0..<head.parent.active_n {
		entry := head.parent.active[i]
		if entry.phase == .Dispatched && !(waiting && entry.key == head.link.key) {return true}
	}
	if head.link.phase == .Started {
		for i in 0..<head.child.active_n {
			if head.child.active[i].phase == .Dispatched {return true}
		}
	}
	return false
}

// Exact admission of the two plans for this header. Plans stay host owned.
@(private)
family_plans_match :: proc(plans: Family_Plans, header: rs.Family_Header) -> bool {
	if plans.parent == nil || plans.child == nil {return false}
	call, shaped := rs.family_shape(plans.parent, plans.child)
	return shaped && call == header.call_step
}
