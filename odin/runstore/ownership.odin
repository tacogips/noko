package runstore

import rs "../runstate"
import "core:sync"

// Never reset this counter when an owner closes. A saturated counter refuses
// further acquisitions instead of recycling a token.
@(private)
generation_counter: u64

@(private)
next_generation_from :: proc "contextless" (counter: ^u64) -> (u64, bool) {
	if counter == nil {return 0, false}
	current := sync.atomic_load(counter)
	for current != max(u64) {
		observed, exchanged := sync.atomic_compare_exchange_weak(counter, current, current + 1)
		if exchanged {return current + 1, true}
		current = observed
	}
	return 0, false
}

@(private)
next_generation :: proc "contextless" () -> (u64, bool) {
	return next_generation_from(&generation_counter)
}

// These private guards are used only after the host has obtained its real PID
// and verified the pinned descriptors. They do not acquire an OS lock.
@(private)
owner_valid :: proc "contextless" (owner: ^Owner, token: u64, pid: i32) -> bool {
	return owner != nil && owner.self == owner && owner.live && !owner.poisoned &&
		pid > 0 && owner.pid == pid && token != 0 && owner.generation == token
}

@(private)
invalidate_cursor :: proc "contextless" (owner: ^Owner) {
	owner.workspace = nil
	owner.review = nil
	owner.plan = nil
	owner.active_stamp = {}
	owner.verified = {}
}

// Invalidate even on failure: a failed rebuild cannot preserve an old cursor.
// The caller publishes this stamp only after replay and durability barriers.
@(private)
install_cursor :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, head: ^rs.Workspace, summary: Summary) -> (Stamp, Reason) {
	if !owner_valid(owner, token, pid) {return {}, .Ownership_Lost}
	invalidate_cursor(owner)
	if head == nil || head.header.identity != summary.identity || head.revision != summary.revision || summary.revision == 0 {
		return {}, .Invalid
	}
	if owner.cursor == max(u64) {return {}, .Limit}
	owner.cursor += 1
	stamp := Stamp{generation = token, cursor = owner.cursor, identity = summary.identity, revision = summary.revision, digest = summary.digest}
	owner.active_stamp = stamp
	owner.workspace = head
	return stamp, .None
}

@(private)
cursor_valid :: proc "contextless" (owner: ^Owner, token: u64, pid: i32, stamp: Stamp, head: ^rs.Workspace) -> bool {
	return owner_valid(owner, token, pid) && head != nil && owner.workspace == head &&
		stamp == owner.active_stamp && stamp.generation == token && stamp.cursor != 0 &&
		head.header.identity == stamp.identity && head.revision == stamp.revision
}
