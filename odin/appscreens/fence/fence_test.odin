#+test
package screenfence

import "core:testing"

@(test)
key_round_trip :: proc(t: ^testing.T) {
	Case :: struct {
		stamp:      u64,
		index:      int,
		key:        u64,
	}
	cases := [?]Case {
		{1, 0, 4096},
		{1, 5, 4101},
		{3, 4095, 16383},
		{1 << 44 - 1, 4095, 1 << 56 - 1},
	}
	for c in cases {
		key := key_make(c.stamp, c.index)
		testing.expect_value(t, key, c.key)
		index, ok := key_open(key, c.stamp, 4096)
		testing.expect(t, ok)
		testing.expect_value(t, index, c.index)
	}
}

@(test)
key_refuses :: proc(t: ^testing.T) {
	testing.expect_value(t, key_make(0, 1), u64(0))
	testing.expect_value(t, key_make(1 << 44, 1), u64(0))
	testing.expect_value(t, key_make(1, -1), u64(0))
	testing.expect_value(t, key_make(1, 4096), u64(0))
	for stamp in u64(0) ..= 3 {
		_, ok := key_open(0, stamp, 4096)
		testing.expect(t, !ok)
	}
	_, ok := key_open(key_make(1, 5), 1, 5)
	testing.expect(t, !ok)
}

@(test)
key_is_fenced :: proc(t: ^testing.T) {
	index, ok := key_open(4101, 1, 10)
	testing.expect(t, ok)
	testing.expect_value(t, index, 5)
	_, stale := key_open(4101, 2, 10)
	testing.expect(t, !stale)
}

@(test)
ask_path :: proc(t: ^testing.T) {
	a: Ask
	next, post := ask_step(a, {kind = .Need, key = 4101})
	testing.expect(t, post)
	a = next
	testing.expect_value(t, a, Ask{})
	a, post = ask_step(a, {kind = .Posted, key = 4101, ticket = 7})
	testing.expect(t, !post)
	testing.expect_value(t, a, Ask{ticket = 7, asked = 4101})
	a, post = ask_step(a, {kind = .Need, key = 4101})
	testing.expect(t, !post)
	a, post = ask_step(a, {kind = .Outcome, ticket = 7, done = true})
	testing.expect(t, !post)
	testing.expect_value(t, a, Ask{asked = 4101})
	// Accepted but its data not yet shown: no second request.
	a, post = ask_step(a, {kind = .Need, key = 4101})
	testing.expect(t, !post)
}

// Every combination of the fields, against the rows of the table of section 6.1
// written out as literals.
@(test)
ask_table :: proc(t: ^testing.T) {
	tickets := [?]u64{0, 7}
	askeds := [?]u64{0, 4101, 4102}
	keys := [?]u64{0, 4101}
	events := [?]u64{0, 7, 8}
	bools := [?]bool{false, true}
	for ticket in tickets {
		for asked in askeds {
			before := Ask{ticket = ticket, asked = asked}
			for key in keys {
				for shown in bools {
					next, post := ask_step(before, {kind = .Need, key = key, shown = shown})
					want := ticket == 0 && key == 4101 && !shown && asked != 4101
					testing.expectf(t, next == before && post == want, "need %v key %v shown %v: %v %v", before, key, shown, next, post)
				}
				for event in events {
					next, post := ask_step(before, {kind = .Posted, key = key, ticket = event})
					want := before
					if ticket == 0 && event == 7 && key == 4101 {want = {ticket = 7, asked = 4101}}
					if ticket == 0 && event == 8 && key == 4101 {want = {ticket = 8, asked = 4101}}
					testing.expectf(t, next == want && !post, "posted %v key %v ticket %v: %v", before, key, event, next)
				}
			}
			for event in events {
				for done in bools {
					next, post := ask_step(before, {kind = .Outcome, ticket = event, done = done})
					want := before
					if ticket == 7 && event == 7 && done {want = {ticket = 0, asked = asked}}
					if ticket == 7 && event == 7 && !done {want = {}}
					testing.expectf(t, next == want && !post, "outcome %v ticket %v done %v: %v", before, event, done, next)
				}
			}
		}
	}
}

@(test)
ask_stale_retries :: proc(t: ^testing.T) {
	a, post := ask_step({}, {kind = .Need, key = 4101})
	testing.expect(t, post)
	a, _ = ask_step(a, {kind = .Posted, key = 4101, ticket = 3})
	a, _ = ask_step(a, {kind = .Outcome, ticket = 3, done = false})
	testing.expect_value(t, a, Ask{})
	a, post = ask_step(a, {kind = .Need, key = 4101})
	testing.expect(t, post)
	a, _ = ask_step(a, {kind = .Posted, key = 4101, ticket = 4})
	a, post = ask_step(a, {kind = .Need, key = 4101})
	testing.expect(t, !post)
}
