#+test
package appdecide

import "core:math"
import "core:testing"

@(test)
rows_match_scan :: proc(t: ^testing.T) {
	for count in 0 ..= 6 {
		for row in i64(1) ..= 5 {
			for view in i64(0) ..= 12 {
				for offset in i64(-3) ..= 40 {
					// By hand: the offset clamped into the content.
					o := offset
					limit := i64(count) * row - view
					if limit < 0 {limit = 0}
					if o < 0 {o = 0}
					if o > limit {o = limit}
					first, end := visible_rows(offset, count, row, view)
					for i in 0 ..< count {
						meets := i64(i) * row < o + view && o < (i64(i) + 1) * row
						drawn := i >= first && i < end
						testing.expectf(t, meets == drawn, "count %d row %d view %d offset %d index %d: [%d, %d)", count, row, view, offset, i, first, end)
					}
					testing.expect(t, first >= 0 && end >= first && end <= count)
				}
			}
		}
	}
}

@(test)
rows_values :: proc(t: ^testing.T) {
	ROW :: i64(44 * 64)
	VIEW :: i64(440 * 64)
	first, end := visible_rows(0, 1000, ROW, VIEW)
	testing.expect_value(t, [2]int{first, end}, [2]int{0, 10})
	first, end = visible_rows(64, 1000, ROW, VIEW)
	testing.expect_value(t, [2]int{first, end}, [2]int{0, 11})
	testing.expect_value(t, clamp_offset(9999999, 1000, ROW, VIEW), i64(2787840))
	first, end = visible_rows(9999999, 1000, ROW, VIEW)
	testing.expect_value(t, [2]int{first, end}, [2]int{990, 1000})
}

@(test)
rows_refuse :: proc(t: ^testing.T) {
	bad := [][3]i64{{-1, 1, 1}, {1, -1, 1}, {1, 1, -1}, {1, 0, 1}, {1 << 20 + 1, 1, 1}, {1, 1 << 16 + 1, 1}, {1, 1, 1 << 24 + 1}}
	for v in bad {
		first, end := visible_rows(0, int(v[0]), v[1], v[2])
		testing.expectf(t, first == 0 && end == 0, "%v", v)
		testing.expect_value(t, clamp_offset(5, int(v[0]), v[1], v[2]), i64(0))
		testing.expect_value(t, max_offset(int(v[0]), v[1], v[2]), i64(0))
		testing.expect_value(t, reveal_row(5, 0, int(v[0]), v[1], v[2]), i64(0))
		testing.expect_value(t, scroll_offset(5, 1, false, int(v[0]), v[1], v[2]), i64(0))
	}
}

@(test)
reveal_and_scroll :: proc(t: ^testing.T) {
	ROW :: i64(2816)
	VIEW :: i64(28160)
	testing.expect_value(t, reveal_row(0, 9, 1000, ROW, VIEW), i64(0))
	testing.expect_value(t, reveal_row(0, 10, 1000, ROW, VIEW), i64(2816))
	testing.expect_value(t, reveal_row(28160, 2, 1000, ROW, VIEW), i64(5632))
	testing.expect_value(t, reveal_row(0, 5, 1000, ROW, 1000), i64(14080)) // lower than one row
	testing.expect_value(t, scroll_offset(28160, 1.5, true, 1000, ROW, VIEW), i64(28064))
	testing.expect_value(t, scroll_offset(28160, 1, false, 1000, ROW, VIEW), i64(25344))
	testing.expect_value(t, scroll_offset(28160, -1, false, 1000, ROW, VIEW), i64(30976))
	testing.expect_value(t, scroll_offset(28160, math.nan_f64(), true, 1000, ROW, VIEW), i64(28160))
	testing.expect_value(t, scroll_offset(28160, math.inf_f64(1), false, 1000, ROW, VIEW), i64(28160))
	testing.expect_value(t, scroll_offset(28160, 1e300, true, 1000, ROW, VIEW), i64(0))
}

@(test)
confirm_path :: proc(t: ^testing.T) {
	c: Confirm
	sends := 0
	step :: proc(t: ^testing.T, c: ^Confirm, sends: ^int, e: Confirm_Event) {
		next, send := confirm_step(c^, e)
		c^ = next
		if send {sends^ += 1}
	}
	step(t, &c, &sends, {kind = .Arm, run = 7, live = true})
	testing.expect_value(t, c, Confirm{phase = .Armed, run = 7})
	step(t, &c, &sends, {kind = .Shown, run = 7})
	testing.expect_value(t, c, Confirm{phase = .Ready, run = 7})
	step(t, &c, &sends, {kind = .Confirm, live = true})
	testing.expect_value(t, c, Confirm{phase = .Sent, run = 7})
	step(t, &c, &sends, {kind = .Confirm, live = true})
	step(t, &c, &sends, {kind = .Posted, ticket = 3})
	testing.expect_value(t, c, Confirm{phase = .Sent, run = 7, ticket = 3})
	step(t, &c, &sends, {kind = .Outcome, ticket = 2})
	testing.expect_value(t, c.phase, Confirm_Phase.Sent)
	step(t, &c, &sends, {kind = .Outcome, ticket = 3})
	testing.expect_value(t, c, Confirm{})
	testing.expect_value(t, sends, 1)
}

// The table of section 6.3, written out again.
@(private = "file")
expected :: proc(c: Confirm, e: Confirm_Event) -> (Confirm, bool) {
	switch {
	case e.kind == .Arm && e.live && e.run != 0 && (c.phase == .Idle || c.phase == .Armed || c.phase == .Ready):
		return {phase = .Armed, run = e.run}, false
	case e.kind == .Shown && c.phase == .Armed && e.run == c.run:
		return {phase = .Ready, run = c.run, ticket = c.ticket}, false
	case e.kind == .Confirm && e.live && c.phase == .Ready:
		return {phase = .Sent, run = c.run}, true
	case e.kind == .Confirm && !e.live && c.phase == .Ready:
		return {}, false
	case e.kind == .Back && (c.phase == .Armed || c.phase == .Ready):
		return {}, false
	case e.kind == .Data && !e.live && (c.phase == .Armed || c.phase == .Ready):
		return {}, false
	case e.kind == .Posted && e.ticket != 0 && c.phase == .Sent && c.ticket == 0:
		return {phase = .Sent, run = c.run, ticket = e.ticket}, false
	case e.kind == .Refused && c.phase == .Sent && c.ticket == 0:
		return {}, false
	case e.kind == .Outcome && c.phase == .Sent && e.ticket == c.ticket && e.ticket != 0:
		return {}, false
	}
	return c, false
}

@(test)
confirm_table :: proc(t: ^testing.T) {
	states := [?]Confirm {
		{},
		{phase = .Armed, run = 1},
		{phase = .Ready, run = 1},
		{phase = .Sent, run = 1},
		{phase = .Sent, run = 1, ticket = 5},
	}
	for c in states {
		for kind in Confirm_Event_Kind {
			for run in ([]u64{0, 1, 2}) {
				for ticket in ([]u64{0, 5, 6}) {
					for live in ([]bool{false, true}) {
						e := Confirm_Event{kind = kind, run = run, ticket = ticket, live = live}
						next, send := confirm_step(c, e)
						want, want_send := expected(c, e)
						testing.expectf(t, next == want && send == want_send, "%v + %v = %v %v, want %v %v", c, e, next, send, want, want_send)
					}
				}
			}
		}
	}
}

@(test)
confirm_undrawn :: proc(t: ^testing.T) {
	c, send := confirm_step({}, {kind = .Arm, run = 1, live = true})
	testing.expect(t, !send)
	c, send = confirm_step(c, {kind = .Confirm, live = true})
	testing.expect(t, !send)
	c, send = confirm_step(c, {kind = .Confirm, live = true})
	testing.expect(t, !send)
	testing.expect_value(t, c.phase, Confirm_Phase.Armed)
}

@(test)
turn_table :: proc(t: ^testing.T) {
	Case :: struct {
		phase:             Phase,
		open, close, quit: bool,
		act:               Act,
		kept_open:         bool,
	}
	cases := [32]Case {
		{.Idle, false, false, false, .Wait, false}, {.Idle, true, false, false, .Open, false},
		{.Idle, false, true, false, .Wait, false}, {.Idle, true, true, false, .Open, false},
		{.Idle, false, false, true, .Quit, false}, {.Idle, true, false, true, .Quit, false},
		{.Idle, false, true, true, .Quit, false}, {.Idle, true, true, true, .Quit, false},
		{.Live, false, false, false, .Wait, false}, {.Live, true, false, false, .Focus, false},
		{.Live, false, true, false, .Close, false}, {.Live, true, true, false, .Close, false},
		{.Live, false, false, true, .Quit, false}, {.Live, true, false, true, .Quit, false},
		{.Live, false, true, true, .Quit, false}, {.Live, true, true, true, .Quit, false},
		{.Draining, false, false, false, .Wait, false}, {.Draining, true, false, false, .Wait, true},
		{.Draining, false, true, false, .Wait, false}, {.Draining, true, true, false, .Wait, true},
		{.Draining, false, false, true, .Quit, false}, {.Draining, true, false, true, .Quit, false},
		{.Draining, false, true, true, .Quit, false}, {.Draining, true, true, true, .Quit, false},
		{.Ended, false, false, false, .Wait, false}, {.Ended, true, false, false, .Wait, true},
		{.Ended, false, true, false, .Wait, false}, {.Ended, true, true, false, .Wait, true},
		{.Ended, false, false, true, .Quit, false}, {.Ended, true, false, true, .Quit, false},
		{.Ended, false, true, true, .Quit, false}, {.Ended, true, true, true, .Quit, false},
	}
	for c in cases {
		act, left := decide_turn(c.phase, {c.open, c.close, c.quit})
		testing.expectf(t, act == c.act && left == Intents{open = c.kept_open}, "%v: %v %v", c, act, left)
	}
}
