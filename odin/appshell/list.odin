#+build darwin
// A list of equal rows that draws only what is visible.
package appshell

import "core:math"

import decide "decide"
import list_nav "../../vendor/emaki/odin/list_nav"
import ui "../../vendor/emaki/odin/gekko/ui"
import window "../../vendor/emaki/odin/gekko/window"

List :: struct {
	offset: i64, // in 1/64 points
}

@(private)
units :: proc "contextless" (value: f32) -> i64 {
	v := f64(value)
	if !(v > 0) || v > decide.MAX_VIEW {return 0}
	return i64(math.round(v * decide.UNIT))
}

// The visible rows [first, end). Also clamps the offset to the content.
list_range :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32) -> (first, end: int) {
	l.offset = decide.clamp_offset(l.offset, count, units(row_height), units(area.height))
	return decide.visible_rows(l.offset, count, units(row_height), units(area.height))
}

list_row :: proc(l: ^List, area: ui.Rect, row_height: f32, index: int) -> ui.Rect {
	top := i64(index) * units(row_height) - l.offset
	return {area.left, area.top + f32(f64(top) / decide.UNIT), area.width, row_height}
}

// True when the offset changed.
list_scroll :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32, e: Event) -> bool {
	if e.kind != .Scroll || !ui.rect_contains(area, e.point) {return false}
	next := decide.scroll_offset(l.offset, e.dy, e.precise, count, units(row_height), units(area.height))
	changed := next != l.offset
	l.offset = next
	return changed
}

// Scrolls the row into view. True when the offset changed, which can happen
// without a change of the selection, so the caller has to redraw.
list_reveal :: proc(l: ^List, area: ui.Rect, count: int, row_height: f32, index: int) -> bool {
	next := decide.reveal_row(l.offset, index, count, units(row_height), units(area.height))
	changed := next != l.offset
	l.offset = next
	return changed
}

// The selection after an Up or Down key, else ok false.
list_step :: proc(selected: Maybe(int), count: int, key: u16, modified: bool) -> (index: int, ok: bool) {
	nav := list_nav.Key.Other
	switch key {
	case window.KEY_UP:
		nav = .Up
	case window.KEY_DOWN:
		nav = .Down
	}
	command := list_nav.list_key(nav, modified, false)
	if command != .Up && command != .Down {return 0, false}
	return list_nav.step_index(selected, count, command == .Down)
}
