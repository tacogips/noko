package tui

import "core:c"
import "core:sys/posix"
import "core:time"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import host "../runhost"
import input "../terminalinput"

PASTE_ON :: "\x1b[?2004h"
PASTE_OFF :: "\x1b[?2004l"

// Host is every effect of one interactive session. The command binds it to the
// real terminal and store. Headless checks bind a recording sink.
Host :: struct {
	user:    rawptr,
	open:    proc(user: rawptr) -> bool,
	// One write attempt. The flag marks an interrupted call that may retry.
	write:   proc(user: rawptr, data: []byte) -> (int, bool),
	size:    proc(user: rawptr) -> (width, height: int, ok: bool),
	read:    proc(user: rawptr, dst: []byte) -> (int, bool),
	draw:    proc(user: rawptr, screen: ^ui.Screen) -> bool,
	refresh: proc(user: rawptr, report: ^host.Report) -> bool,
	now:     proc(user: rawptr) -> i64, // monotonic milliseconds
	close:   proc(user: rawptr) -> bool,
	// Optional. Sees the final input and list state once.
	observe: proc(user: rawptr, state: ^input.State, list: ui.List),
	// Whether read would return bytes at once. Only the run list needs it.
	waiting: proc(user: rawptr) -> bool,
}

// Runs one session. After a successful open the paste mode is disabled and the
// terminal is closed on every path, even after a partial enable.
run_session :: proc(h: Host, report: ^host.Report) -> bool {
	if !h.open(h.user) {return false}
	ok := send(h, PASTE_ON)
	if ok {ok = watch(h, report)}
	disabled := send(h, PASTE_OFF)
	closed := h.close(h.user)
	return ok && disabled && closed
}

@(private)
send :: proc(h: Host, text: string) -> bool {
	data := transmute([]byte)text
	done := 0
	for done < len(data) {
		n, interrupted := h.write(h.user, data[done:])
		if n < 0 && interrupted {continue}
		if n <= 0 || n > len(data) - done {return false}
		done += n
	}
	return true
}

@(private)
row_of :: proc(user: rawptr, index: int, buf: []u8) -> string {
	return receipt_text(buf, (^host.View)(user), index)
}

@(private)
watch :: proc(h: Host, report: ^host.Report) -> bool {
	s: ui.Screen
	defer ui.destroy(&s)
	list: ui.List
	state: input.State
	defer if h.observe != nil {h.observe(h.user, &state, list)}
	keys: [64]byte
	redraw := true
	for {
		width, height, ok := h.size(h.user)
		if !ok {return false}
		if redraw || width != s.width || height != s.height {
			if !ui.resize(&s, width, height) {return false}
			paint(&s, &list, &report.view, &state)
			if !h.draw(h.user, &s) {return false}
			redraw = false
		}
		n, read_ok := h.read(h.user, keys[:])
		if !read_ok || n < 0 || n > len(keys) {return false}
		now := h.now(h.user)
		if input.tick(&state, now) == .Fail {return false}
		refresh := false
		for key in keys[:n] {
			switch input.step(&state, key, now) {
			case .None:
				continue
			case .Quit:
				return true
			case .Fail:
				return false
			case .Down:
				list.selected += 1
			case .Up:
				list.selected = max(0, list.selected - 1)
			case .Refresh:
				refresh = true
			case .Find:
				// A find sees the snapshot that an earlier refresh asked for.
				if refresh {
					if !h.refresh(h.user, report) {return false}
					refresh = false
				}
				index, found := input.resolve(&state, report.view.receipt_count, {&report.view, row_of})
				if found {list.selected = index}
			case .Redraw:
			}
			redraw = true
		}
		if refresh && !h.refresh(h.user, report) {return false}
	}
}

// --- the real terminal and store -------------------------------------------

@(private)
Live :: struct {
	t:     tty.Session,
	tail:  []string,
	start: time.Tick,
}

@(private)
live_open :: proc(user: rawptr) -> bool {
	return tty.open(&(^Live)(user).t)
}

@(private)
live_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	n := posix.write(posix.STDOUT_FILENO, raw_data(data), c.size_t(len(data)))
	return int(n), n < 0 && posix.errno() == .EINTR
}

@(private)
live_size :: proc(user: rawptr) -> (width, height: int, ok: bool) {
	return tty.size()
}

@(private)
live_read :: proc(user: rawptr, dst: []byte) -> (int, bool) {
	return tty.read(&(^Live)(user).t, dst)
}

@(private)
live_draw :: proc(user: rawptr, screen: ^ui.Screen) -> bool {
	return tty.draw(&(^Live)(user).t, screen, true)
}

@(private)
live_refresh :: proc(user: rawptr, report: ^host.Report) -> bool {
	return host.status_snapshot((^Live)(user).tail, report) == 0
}

@(private)
live_now :: proc(user: rawptr) -> i64 {
	return i64(time.tick_since((^Live)(user).start) / time.Millisecond)
}

@(private)
live_close :: proc(user: rawptr) -> bool {
	return tty.close(&(^Live)(user).t)
}

@(private)
run_live :: proc(tail: []string, report: ^host.Report) -> bool {
	live: Live
	live.tail = tail
	live.start = time.tick_now()
	return run_session(Host{
		user = &live,
		open = live_open,
		write = live_write,
		size = live_size,
		read = live_read,
		draw = live_draw,
		refresh = live_refresh,
		now = live_now,
		close = live_close,
	}, report)
}
