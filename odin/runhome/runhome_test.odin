#+test
package runhome

import sd "../sessiondirectory"
import "core:testing"

@(test)
run_numbers_are_canonical_decimals :: proc(t: ^testing.T) {
	for good in ([?]struct {text: string, n: u64} {{"1", 1}, {"10", 10}, {"18446744073709551615", max(u64)}}) {
		n, ok := number_of(good.text)
		testing.expectf(t, ok && n == good.n, "%q gave %d", good.text, n)
		buf: [MAX_NAME]u8
		testing.expect_value(t, number_text(n, &buf), good.text)
	}
	for bad in ([?]string{"", "0", "01", "+1", "1a", "-1", "18446744073709551616", "999999999999999999999"}) {
		_, ok := number_of(bad)
		testing.expectf(t, !ok, "admitted %q", bad)
	}
}

@(test)
the_next_number_is_one_above_the_greatest :: proc(t: ^testing.T) {
	choose :: proc(names: ..string) -> (u64, bool) {
		f: Fold
		for name in names {fold(&f, name)}
		return next(f)
	}
	n, ok := choose()
	testing.expect(t, ok && n == 1)
	n, ok = choose("1", "2", "9")
	testing.expect(t, ok && n == 10)
	n, ok = choose("3")
	testing.expect(t, ok && n == 4)
	n, ok = choose("3", "x", "007")
	testing.expect(t, ok && n == 4)
	_, ok = choose("18446744073709551615")
	testing.expect(t, !ok)
}

@(test)
classification_follows_the_table :: proc(t: ^testing.T) {
	full := Evidence{private = true, journal = true, readable = true}
	with :: proc(base: Evidence, change: proc(e: ^Evidence)) -> State {
		e := base
		change(&e)
		return classify(e)
	}
	testing.expect_value(t, classify({}), State.Unreadable)
	testing.expect_value(t, classify({journal = true}), State.Unreadable)
	testing.expect_value(t, classify({private = false, journal = true, readable = true, terminal = true, ending = .Completed}), State.Unreadable)
	testing.expect_value(t, classify({private = true}), State.Not_Recorded)
	testing.expect_value(t, classify({private = true, journal = true, busy = true}), State.Running)
	testing.expect_value(t, classify({private = true, journal = true}), State.Unreadable)
	testing.expect_value(t, with(full, proc(e: ^Evidence) {e.terminal, e.ending = true, .Completed}), State.Completed)
	testing.expect_value(t, with(full, proc(e: ^Evidence) {e.terminal, e.ending = true, .Cancelled}), State.Cancelled)
	testing.expect_value(t, with(full, proc(e: ^Evidence) {e.terminal, e.ending = true, .Failed}), State.Failed)
	testing.expect_value(t, with(full, proc(e: ^Evidence) {e.terminal, e.ending = true, .Nonterminal}), State.Unreadable)
	testing.expect_value(t, with(full, proc(e: ^Evidence) {e.pending = true}), State.Waiting)
	testing.expect_value(t, classify(full), State.Nonterminal)
	testing.expect_value(t, state_name(.Not_Recorded), "not_recorded")
	testing.expect_value(t, state_title(.Not_Recorded), "Not recorded")
	testing.expect_value(t, sd.status_name(.Completed), state_name(.Completed))
}
