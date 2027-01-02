#+build darwin
// The status menu as values, so that it is published only when it changes.
package appshell

import status_item "../../vendor/emaki/odin/gekko/status_item"

MAX_MENU_ROWS :: 5 // per screen
@(private)
MAX_MENU_TITLE :: 200
@(private)
MENU_CAP :: MAX_MENU_ROWS * MAX_SCREENS

@(private)
ID_OPEN :: u64(1)
@(private)
ID_REFRESH :: u64(2)
@(private)
ID_QUIT :: u64(3)
@(private)
ID_FAILURE :: u64(4)
@(private)
ID_ROWS :: u64(100)

@(private)
Menu_Row :: struct {
	section: int,
	key:     u64,
	title:   [MAX_MENU_TITLE]u8,
	n:       int,
}

Menu :: struct {
	badge:   int, // screens add their number of active items
	partial: bool, // a screen has not counted everything: the badge is incomplete
	screen:  int, // the section whose menu proc is running
	taken:   int, // rows of that screen
	rows:    [MENU_CAP]Menu_Row,
	count:   int,
	title:   [32]u8,
	title_n: int,
	failure: [64]u8,
	failure_n: int,
}

// False when the screen has 5 rows already.
menu_add :: proc(m: ^Menu, title: string, key: u64) -> bool {
	if m.taken >= MAX_MENU_ROWS || m.count >= MENU_CAP {return false}
	row := &m.rows[m.count]
	row^ = {section = m.screen, key = key}
	row.n = sanitize(row.title[:], title)
	if row.n == 0 {return false}
	m.taken += 1
	m.count += 1
	return true
}

// Storage for one spec. The strings borrow the menu; the desk copies them.
@(private)
Menu_Spec :: struct {
	head:     [2]status_item.Row,
	screens:  [MENU_CAP]status_item.Row,
	tail:     [2]status_item.Row,
	sections: [3]status_item.Section,
}

@(private)
menu_spec :: proc(m: ^Menu, out: ^Menu_Spec) -> status_item.Spec {
	heads := 0
	if m.failure_n > 0 {
		out.head[heads] = {kind = .Action, id = ID_FAILURE, title = string(m.failure[:m.failure_n])}
		heads += 1
	}
	out.head[heads] = {kind = .Action, id = ID_OPEN, title = "Open Noko", enabled = true}
	heads += 1
	for i in 0 ..< m.count {
		out.screens[i] = {
			kind    = .Action,
			id      = ID_ROWS + u64(i),
			title   = string(m.rows[i].title[:m.rows[i].n]),
			enabled = true,
		}
	}
	out.tail = {
		{kind = .Action, id = ID_REFRESH, title = "Refresh", enabled = true},
		{kind = .Action, id = ID_QUIT, title = "Quit Noko", enabled = true},
	}
	n := 0
	out.sections[n] = {rows = out.head[:heads]}
	n += 1
	if m.count > 0 {
		out.sections[n] = {rows = out.screens[:m.count]}
		n += 1
	}
	out.sections[n] = {rows = out.tail[:]}
	n += 1
	return status_item.Spec{title = string(m.title[:m.title_n]), tooltip = "Noko", sections = out.sections[:n]}
}
