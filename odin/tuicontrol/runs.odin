// Pure decisions of the run list of `noko tui`: which run is selected, what is
// read next and what a timed poll reads again. Every row type embeds
// `using mark: Run_Mark`, rows are strictly descending by n, and the caller owns
// them. Contract: docs/migration/noko-tui-list.md
package tuicontrol

// Time between two automatic polls.
RUNS_POLL_MS :: u64(2000)
RUNS_AHEAD :: 1024 // newest rows that are read before they are visible

// What is known about a run, as far as reading again is concerned.
Run_Class :: enum u8 {
	Unread,
	Moving, // may change by itself: a poll reads it again
	Settled, // read again only when asked
}

// The part of a row that these procedures read and write.
Run_Mark :: struct {
	n:     u64, // never zero
	class: Run_Class,
	stale: bool, // read, and to be read again
}

// The state of the list. The zero value selects the first scan's newest run.
Runs :: struct {
	selected: u64, // a run number, zero only without rows
	open:     u64, // zero on the list screen
	poll_at:  u64,
}

// Whether this row is to be read.
runs_wants :: proc "contextless" (m: Run_Mark) -> bool {
	return m.class == .Unread || m.stale
}

// The row of the selected number, else the next older one, else the last.
runs_index :: proc "contextless" (s: Runs, rows: []$R) -> int {
	if len(rows) == 0 {return -1}
	if s.selected == 0 {return 0}
	low, high := 0, len(rows)
	for low < high {
		middle := low + (high - low) / 2
		if rows[middle].n > s.selected {low = middle + 1} else {high = middle}
	}
	return min(low, len(rows) - 1)
}

// Select the row at index, clamped. Nothing changes while a run is open.
runs_pick :: proc "contextless" (s: ^Runs, rows: []$R, index: int) {
	if s.open != 0 {return}
	s.selected = 0
	if len(rows) > 0 {s.selected = rows[clamp(index, 0, len(rows) - 1)].n}
}

// Take a new scan. Rows with an equal number are kept whole. List screen only.
runs_adopt :: proc "contextless" (s: ^Runs, old, fresh: []$R) {
	at := 0
	for &row in fresh {
		for at < len(old) && old[at].n > row.n {at += 1}
		if at < len(old) && old[at].n == row.n {row = old[at]}
	}
	runs_pick(s, fresh, runs_index(s^, fresh))
}

// Open the selected run and ask for a fresh read of it.
runs_open :: proc "contextless" (s: ^Runs, rows: []$R) -> bool {
	index := runs_index(s^, rows)
	if s.open != 0 || index < 0 || rows[index].n != s.selected {return false}
	s.open = s.selected
	rows[index].stale = true
	return true
}

// Back to the list, which is scanned at once.
runs_back :: proc "contextless" (s: ^Runs) {
	if s.open == 0 {return}
	s.open, s.poll_at = 0, 0
}

// Ask for the open run again, or for every row and a scan.
runs_refresh :: proc "contextless" (s: ^Runs, rows: []$R) {
	if s.open != 0 {
		rows[runs_index(s^, rows)].stale = true
		return
	}
	for &row in rows {row.stale = true}
	s.poll_at = 0
}

// first and end bound the visible rows. True asks the caller to scan now.
runs_poll :: proc "contextless" (s: ^Runs, rows: []$R, first, end: int, now: u64) -> (scan: bool) {
	if now < s.poll_at {return false}
	s.poll_at = now + RUNS_POLL_MS if now <= max(u64) - RUNS_POLL_MS else max(u64)
	low, high := clamp(first, 0, len(rows)), clamp(end, 0, len(rows))
	if s.open != 0 {
		low = runs_index(s^, rows)
		high = low + 1
	}
	for i in low ..< high {
		if rows[i].class == .Moving {rows[i].stale = true}
	}
	return s.open == 0
}

// The next row to read: the open one only, else visible ones, else the newest.
runs_next :: proc "contextless" (s: Runs, rows: []$R, first, end: int) -> (index: int, found: bool) {
	if s.open != 0 {
		index = runs_index(s, rows)
		return index, runs_wants(rows[index])
	}
	for i in clamp(first, 0, len(rows)) ..< clamp(end, 0, len(rows)) {
		if runs_wants(rows[i]) {return i, true}
	}
	for i in 0 ..< min(len(rows), RUNS_AHEAD) {
		if runs_wants(rows[i]) {return i, true}
	}
	return 0, false
}
