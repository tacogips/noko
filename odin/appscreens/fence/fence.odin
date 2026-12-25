// Stamped keys and the detail request of the Instances and Settings screens.
// Pure: no IO, no allocation. docs/migration/noko-app-instances.md, section 6.1.
package screenfence

INDEX_BITS :: 12
MAX_INDEX :: 1 << INDEX_BITS // 4096
MAX_STAMP :: u64(1) << 44 - 1 // so a key is below 1<<56 (appshell.MAX_TARGET_KEY)

MUTANT :: #config(FENCE_MUTANT, "") // test only

// stamp << 12 | index. 0, which is never a key, for stamp 0, a stamp above
// MAX_STAMP or an index outside [0, MAX_INDEX).
key_make :: proc "contextless" (stamp: u64, index: int) -> u64 {
	if stamp == 0 || stamp > MAX_STAMP || index < 0 || index >= MAX_INDEX {return 0}
	return stamp << INDEX_BITS | u64(index)
}

// ok only for a key of exactly this stamp with index < count.
key_open :: proc "contextless" (key, stamp: u64, count: int) -> (index: int, ok: bool) {
	if key == 0 {return 0, false}
	when MUTANT != "stale_key" {
		if stamp == 0 || key >> INDEX_BITS != stamp {return 0, false}
	}
	index = int(key & (MAX_INDEX - 1))
	if index >= count {return 0, false}
	return index, true
}

// The request for the details of the selected row.
Ask :: struct {
	ticket: u64, // the request on its way, 0 none
	asked:  u64, // key of the last accepted request that was not refused, 0 none
}

Ask_Kind :: enum u8 {
	Need,
	Posted,
	Outcome,
}

Ask_Event :: struct {
	kind:   Ask_Kind,
	key:    u64, // Need: key of the selection, 0 none. Posted: the key sent
	shown:  bool, // Need: the data has the details of the selection
	ticket: u64, // Posted, Outcome
	done:   bool, // Outcome: accepted by the reader
}

// post is true when the caller must post the request now. If the hub refuses the
// post no event is sent, so the next Need tries again.
ask_step :: proc "contextless" (a: Ask, e: Ask_Event) -> (next: Ask, post: bool) {
	next = a
	switch e.kind {
	case .Need:
		repeated := a.asked == e.key
		when MUTANT == "ask_repeats" {
			repeated = false
		}
		post = a.ticket == 0 && e.key != 0 && !e.shown && !repeated
	case .Posted:
		if a.ticket == 0 && e.ticket != 0 && e.key != 0 {next = {ticket = e.ticket, asked = e.key}}
	case .Outcome:
		if a.ticket != 0 && e.ticket == a.ticket {
			next.ticket = 0
			if !e.done {next.asked = 0}
		}
	}
	return
}
