// What the Timeline screen wants and what its worker follows. Key 0 is nothing.
// follow.qnt models these procedures and replay/ drives them through its traces.
package rundecide

Follow :: struct {
	wanted:  u64, // what the screen shows; 0 is nothing
	sent:    u64, // what the worker follows, if known
	known:   bool, // sent is valid
	pending: u64, // the key of the outstanding request
	ticket:  u64, // 0: none outstanding
	held:    bool, // the last request failed: wait for new data
	ready:   bool, // the first snapshot arrived, so the source is open
}

follow_start :: proc "contextless" () -> Follow {
	return Follow{known = true}
}

// Another key ends held.
follow_want :: proc "contextless" (f: ^Follow, key: u64) {
	if key != f.wanted {f.held = false}
	f.wanted = key
}

follow_due :: proc "contextless" (f: ^Follow) -> (key: u64, due: bool) {
	open := f.ready
	when MUTANT == "post_unopened" {
		open = true
	}
	free := f.ticket == 0
	when MUTANT == "second_request" {
		free = true
	}
	due = open && free && !f.held && (!f.known || f.wanted != f.sent)
	key = f.wanted
	when MUTANT == "wrong_key" {
		key = f.sent
	}
	return
}

// After an accepted post of the due key.
follow_posted :: proc "contextless" (f: ^Follow, ticket: u64) {
	f.pending = f.wanted
	when MUTANT == "wrong_pending" {
		f.pending = f.sent
	}
	f.ticket = ticket
}

// False for a ticket that is not outstanding. A failed request leaves the
// worker's key unknown and holds the next post until new data arrives.
follow_outcome :: proc "contextless" (f: ^Follow, ticket: u64, worked: bool) -> (mine: bool) {
	if ticket == 0 || ticket != f.ticket {return false}
	f.ticket = 0
	if worked {
		f.sent = f.pending
		f.known = true
		f.held = false
	} else {
		f.known = false
		f.held = true
	}
	return true
}

// Ends held. has_snapshot: the model holds data of this source. It sets ready,
// which never goes back.
follow_data :: proc "contextless" (f: ^Follow, has_snapshot: bool) {
	f.held = false
	if has_snapshot {f.ready = true}
}
