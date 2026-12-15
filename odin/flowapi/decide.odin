package flowapi

// Pure scalar decisions of design.md (obligations P, B and R). They match
// proofs/Flowapi.lean `pageAccepted`, `pageStart`, `pageCount`,
// `slotCanReserve`, `slotNextUsed`, `releasePermit` and `releaseNextOwned`
// guard for guard. No effect, no allocation, no recursion. Every caller (the
// authorizer, the resolver, the session and the host loop) uses these
// procedures; there is no second copy of the arithmetic.

MAX_ITEMS      :: 1024
MAX_PAGE_LIMIT :: 32
MAX_SLOTS      :: 64

// P. Signed arguments arrive as their raw 64-bit pattern, so a negative value
// has the high bit set and exceeds every valid bound. The guard runs before
// any narrowing, subtraction or addition.
page_accepted :: proc "contextless" (n, offset, limit: u64) -> bool {
	return n <= MAX_ITEMS && offset <= n && 1 <= limit && limit <= MAX_PAGE_LIMIT
}

page_start :: proc "contextless" (n, offset, limit: u64) -> u64 {
	if page_accepted(n, offset, limit) { return offset }
	return 0
}

page_count :: proc "contextless" (n, offset, limit: u64) -> u64 {
	if !page_accepted(n, offset, limit) { return 0 }
	rem := n - offset // offset <= n was checked above
	if limit <= rem { return limit }
	return rem
}

// B. One transport attempt consumes one slot before the transport is entered.
slot_can_reserve :: proc "contextless" (slots, used: u64) -> bool {
	return 1 <= slots && slots <= MAX_SLOTS && used < slots
}

slot_next_used :: proc "contextless" (slots, used: u64) -> u64 {
	if slot_can_reserve(slots, used) { return used + 1 }
	return used
}

// R. Orderly release only for an owned resource, with stop requested and no
// active borrow. Kernel teardown after a hard exit is outside this decision.
release_permit :: proc "contextless" (owned, active_borrow, stop_requested: bool) -> bool {
	return owned && stop_requested && !active_borrow
}

release_next_owned :: proc "contextless" (owned, active_borrow, stop_requested: bool) -> bool {
	if release_permit(owned, active_borrow, stop_requested) { return false }
	return owned
}
