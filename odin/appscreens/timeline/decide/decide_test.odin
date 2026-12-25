#+test
package rundecide

import "core:testing"

@(test)
bar_values :: proc(t: ^testing.T) {
	Case :: struct {
		start, end, total: u64,
		track, left, right: i64,
	}
	cases := [?]Case {
		{0, 1000, 1000, 640, 0, 640},
		{500, 750, 1000, 640, 320, 480},
		{999, 1000, 1000, 640, 512, 640},
		{0, 0, 1000, 640, 0, 128},
		{2000, 3000, 1000, 640, 512, 640},
		{0, 0, 0, 640, 0, 128},
		{0, 1000, 1000, 127, 0, 0},
		{0, 1000, 1000, MAX_TRACK + 1, 0, 0},
	}
	for c in cases {
		left, right := bar(c.start, c.end, c.total, c.track)
		testing.expectf(t, left == c.left && right == c.right, "%v: %d, %d", c, left, right)
	}
}

@(test)
bar_scan :: proc(t: ^testing.T) {
	tracks := [?]i64{128, 129, 640}
	for track in tracks {
		last := i64(0)
		for start in u64(0) ..= 50 {
			for end in start ..= 50 {
				left, right := bar(start, end, 50, track)
				testing.expect(t, left >= 0 && right <= track && right - left >= MIN_BAR)
				testing.expect(t, left >= last)
				if end == start {last = left}
			}
		}
	}
}

@(test)
bar_limits :: proc(t: ^testing.T) {
	huge := max(u64)
	left, right := bar(huge, huge, huge, MAX_TRACK)
	testing.expect_value(t, left, MAX_TRACK - MIN_BAR)
	testing.expect_value(t, right, MAX_TRACK)
	left, right = bar(0, huge, 1, MAX_TRACK)
	testing.expect_value(t, left, i64(0))
	testing.expect_value(t, right, MAX_TRACK)
	left, right = bar(huge, huge, 1, MAX_TRACK)
	testing.expect_value(t, left, MAX_TRACK - MIN_BAR)
	testing.expect_value(t, right, MAX_TRACK)
}

@(private = "file")
due_key :: proc(f: ^Follow) -> (u64, bool) {
	key, due := follow_due(f)
	if !due {return 0, false}
	return key, true
}

@(test)
follow_opening :: proc(t: ^testing.T) {
	f := follow_start()
	follow_want(&f, 1)
	_, due := follow_due(&f)
	testing.expect(t, !due)
	follow_data(&f, false) // a change of health alone
	_, due = follow_due(&f)
	testing.expect(t, !due)
	follow_data(&f, true)
	key, ready := due_key(&f)
	testing.expect(t, ready)
	testing.expect_value(t, key, u64(1))
	// A refused post changes nothing, so it stays due.
	key, ready = due_key(&f)
	testing.expect(t, ready && key == 1)
}

@(test)
follow_latest :: proc(t: ^testing.T) {
	f := follow_start()
	follow_data(&f, true)
	follow_want(&f, 1)
	key, due := due_key(&f)
	testing.expect(t, due && key == 1)
	follow_posted(&f, 1)
	follow_want(&f, 2)
	_, due = follow_due(&f)
	testing.expect(t, !due) // one request at a time
	testing.expect(t, follow_outcome(&f, 1, true))
	testing.expect_value(t, f.sent, u64(1))
	key, due = due_key(&f)
	testing.expect(t, due && key == 2)
	follow_posted(&f, 2)
	_, due = follow_due(&f)
	testing.expect(t, !due)
	testing.expect(t, follow_outcome(&f, 2, true))
	testing.expect_value(t, f.sent, u64(2))
	_, due = follow_due(&f)
	testing.expect(t, !due)
}

@(test)
follow_failure :: proc(t: ^testing.T) {
	f := follow_start()
	follow_data(&f, true)
	follow_want(&f, 1)
	follow_posted(&f, 1)
	before := f
	testing.expect(t, !follow_outcome(&f, 99, false))
	testing.expect(t, f == before)
	testing.expect(t, follow_outcome(&f, 1, false))
	testing.expect(t, f.held && !f.known)
	_, due := follow_due(&f)
	testing.expect(t, !due)
	follow_data(&f, true)
	key, ready := due_key(&f)
	testing.expect(t, ready && key == 1)
	follow_posted(&f, 2)
	testing.expect(t, follow_outcome(&f, 2, true))
	testing.expect_value(t, f.sent, u64(1))
}
