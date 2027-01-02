// The pure decisions of the Noko app shell: which rows a list draws, when a
// cancel may be sent and what a resident turn does. No IO and no allocation.
// docs/migration/noko-app-shell.md, section 6.3.
package appdecide

import "core:math"

// Lengths and offsets are whole 1/64 points.
UNIT :: 64

MUTANT :: #config(APPDECIDE_MUTANT, "")

MAX_COUNT :: 1 << 20
MAX_ROW :: 1 << 16
MAX_VIEW :: 1 << 24
@(private)
MAX_DELTA :: 1.0e6

@(private)
valid :: proc "contextless" (count: int, row, view: i64) -> bool {
	return count >= 0 && count <= MAX_COUNT && row > 0 && row <= MAX_ROW && view >= 0 && view <= MAX_VIEW
}

max_offset :: proc "contextless" (count: int, row, view: i64) -> i64 {
	if !valid(count, row, view) {return 0}
	return max(0, i64(count) * row - view)
}

clamp_offset :: proc "contextless" (offset: i64, count: int, row, view: i64) -> i64 {
	if !valid(count, row, view) {return 0}
	return clamp(offset, 0, max_offset(count, row, view))
}

// The rows that meet the view: [first, end).
visible_rows :: proc "contextless" (offset: i64, count: int, row, view: i64) -> (first, end: int) {
	if !valid(count, row, view) {return 0, 0}
	o := clamp_offset(offset, count, row, view)
	first = int(o / row)
	up := row - 1
	when MUTANT == "floor_end" {
		up = 0
	}
	end = int(min(i64(count), (o + view + up) / row))
	end = max(end, first)
	return
}

// Changes the offset only as far as needed to show row index, and shows the top
// of the row when the view is lower than one row.
reveal_row :: proc "contextless" (offset: i64, index, count: int, row, view: i64) -> i64 {
	if !valid(count, row, view) {return 0}
	o := clamp_offset(offset, count, row, view)
	if index < 0 || index >= count {return o}
	top := i64(index) * row
	if top < o {
		o = top
	} else if top + row > o + view {
		o = min(top, top + row - view)
	}
	return clamp_offset(o, count, row, view)
}

// Scroll deltas move the content: a positive dy shows earlier rows. A dy that is
// not finite changes nothing.
scroll_offset :: proc "contextless" (offset: i64, dy: f64, precise: bool, count: int, row, view: i64) -> i64 {
	o := clamp_offset(offset, count, row, view)
	if !valid(count, row, view) || math.is_nan(dy) || math.is_inf(dy) {return o}
	d := clamp(dy, -MAX_DELTA, MAX_DELTA)
	delta := i64(math.round(d * UNIT)) if precise else i64(math.round(d)) * row
	return clamp_offset(o - delta, count, row, view)
}
