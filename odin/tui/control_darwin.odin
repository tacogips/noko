#+build darwin
package tui

// The controller side of `noko tui --control`: terminal lifetime, painting and
// the adapter to one owned worker. Every decision to read, cancel, retry or
// give up is tuicontrol's. This file only carries out its effects.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import host "../runhost"
import lc "../localconfig"
import tc "../tuicontrol"
import input "../terminalinput"

CONTROL_HELP :: "noko tui --control --profile-dir DIR --profile NAME --run-id ID"
CONTROL_HINTS :: "j/k move   r refresh   c cancel   q quit   / find"

// How long an idle worker may take to leave before it is killed.
@(private)
RETIRE_GRACE_MS :: 200

@(private)
WAITING_PHASE :: "Waiting for answer"
@(private)
CONTROL_STATS_BYTES :: max(CAUSE_BYTES, len(WAITING_PHASE)) + len("   receipts ") + NUMBER_BYTES

// Darwin values for spawn setup.
@(private)
SPAWN_CLOEXEC_DEFAULT :: c.short(0x4000)
@(private)
NULL_READ :: c.int(0)
@(private)
NULL_WRITE :: c.int(1)

foreign import libsystem "system:System"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "_NSGetExecutablePath")
	executable_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
	// The signatures match the declarations of odin/workerhost.
	@(private, link_name = "posix_spawn")
	spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
}

@(private)
Worker :: struct {
	pid:        posix.pid_t,
	to, from:   posix.FD,
	live:       bool,
	generation: u64,
	got:        int, // bytes of the reply frame read so far
}

@(private)
Control :: struct {
	sel:    Selection,
	core:   tc.State,
	worker: Worker,
	reply:  ^Wire_Reply,
	view:   host.View, // the last accepted view
	keys:   input.State,
	list:   ui.List,
	term:   tty.Session,
	screen: ui.Screen,
	start:  time.Tick,
	redraw: bool,
	// A worker could not be closed or reaped.
	cleanup_failed: bool,
}

@(private)
control_now :: proc(k: ^Control) -> u64 {
	return u64(time.tick_since(k.start) / time.Millisecond)
}

// False only when an open descriptor failed to close.
@(private)
close_fd :: proc(fd: posix.FD) -> bool {
	return fd < 0 || posix.close(fd) == .OK
}

// Start this image as the private worker.
@(private)
spawn_worker :: proc(sel: Selection, w: ^Worker) -> bool {
	path: [4096]u8
	size := u32(len(path))
	if executable_path(raw_data(path[:]), &size) != 0 {return false}
	dir, dir_error := strings.clone_to_cstring(sel.dir)
	defer delete(dir)
	name, name_error := strings.clone_to_cstring(sel.name)
	defer delete(name)
	id, id_error := strings.clone_to_cstring(sel.id)
	defer delete(id)
	if dir_error != nil || name_error != nil || id_error != nil {return false}
	argv := [?]cstring{cstring(&path[0]), "tui", WORKER_ARG, "--profile-dir", dir, "--profile", name, "--run-id", id, nil}
	return launch_worker(argv[0], raw_data(argv[:]), w)
}

// Spawn path with an empty environment, null standard streams, the command pipe
// on WORKER_IN and the reply pipe on WORKER_OUT. Every other descriptor is closed
// by default. w is published only on success. Only tests name another path.
@(private)
launch_worker :: proc(path: cstring, argv: [^]cstring, w: ^Worker) -> bool {
	commands := [2]posix.FD{-1, -1}
	replies := [2]posix.FD{-1, -1}
	// Copies of the child ends above every protocol target.
	sources := [2]posix.FD{-1, -1}
	published := false
	defer {
		close_fd(commands[0])
		close_fd(replies[1])
		close_fd(sources[0])
		close_fd(sources[1])
		if !published {
			close_fd(commands[1])
			close_fd(replies[0])
		}
	}
	for ends in ([]^[2]posix.FD{&commands, &replies}) {
		if posix.pipe(ends) != .OK {return false}
		for fd in ends^ {
			if posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 {return false}
		}
	}
	above := c.int(max(WORKER_IN, WORKER_OUT)) + 1
	for fd, i in ([]posix.FD{commands[0], replies[1]}) {
		sources[i] = posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, above))
		if sources[i] < 0 {return false}
	}
	actions, attr: rawptr
	if actions_init(&actions) != 0 {return false}
	defer actions_destroy(&actions)
	if attr_init(&attr) != 0 {return false}
	defer attr_destroy(&attr)
	if attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT) != 0 ||
	   actions_open(&actions, 0, "/dev/null", NULL_READ, 0) != 0 ||
	   actions_open(&actions, 1, "/dev/null", NULL_WRITE, 0) != 0 ||
	   actions_open(&actions, 2, "/dev/null", NULL_WRITE, 0) != 0 ||
	   actions_dup2(&actions, c.int(sources[0]), c.int(WORKER_IN)) != 0 ||
	   actions_dup2(&actions, c.int(sources[1]), c.int(WORKER_OUT)) != 0 {
		return false
	}
	envp := [1]cstring{nil}
	pid: c.int
	if spawn(&pid, path, &actions, &attr, argv, raw_data(envp[:])) != 0 || pid <= 0 {return false}
	w.pid, w.to, w.from, w.live, w.got = posix.pid_t(pid), commands[1], replies[0], true, 0
	published = true
	return true
}

// Close both pipes, wait out the grace, then kill. True when both pipes closed
// and the owned child was reaped. A child that is no longer ours is never
// signalled. A second call does nothing.
@(private)
retire_worker :: proc(w: ^Worker, grace_ms: int) -> bool {
	if !w.live {return true}
	closed_to := close_fd(w.to)
	closed_from := close_fd(w.from)
	closed := closed_to && closed_from
	w.live, w.got = false, 0
	// Zero or a negative pid would signal a whole process group.
	if w.pid <= 0 {return closed}
	status: i32
	started := time.tick_now()
	for {
		waited := posix.waitpid(w.pid, &status, {.NOHANG})
		if waited == w.pid {return closed}
		if waited < 0 {
			if posix.errno() == .EINTR {continue}
			return false
		}
		if time.tick_since(started) >= time.Duration(grace_ms) * time.Millisecond {break}
		time.sleep(5 * time.Millisecond)
	}
	if posix.kill(w.pid, .SIGKILL) != .OK {return false}
	for {
		waited := posix.waitpid(w.pid, &status, {})
		if waited == w.pid {return closed}
		if waited >= 0 || posix.errno() != .EINTR {return false}
	}
}

@(private)
send_request :: proc(k: ^Control, e: tc.Effect) -> bool {
	q := Wire_Request{
		length = u32(size_of(Wire_Request)),
		kind = e.kind,
		generation = e.generation,
		request = e.request,
		revision = e.revision,
		chain = e.chain,
		pin = e.target.pin,
	}
	return k.worker.live && write_exact(k.worker.to, mem.ptr_to_bytes(&q))
}

@(private)
apply :: proc(k: ^Control, event: tc.Event) {
	e := event
	e.now = control_now(k)
	before := k.core
	effect := tc.step(&k.core, e)
	if k.core != before {k.redraw = true}
	switch effect.kind {
	case .None:
	case .Retire:
		if !retire_worker(&k.worker, 0) {k.cleanup_failed = true}
	case .Start:
		// A replacement never overlaps a worker that was not reaped.
		if !retire_worker(&k.worker, 0) {
			k.cleanup_failed = true
			apply(k, {kind = .Lost, generation = effect.generation})
			return
		}
		k.worker.generation = effect.generation
		if !spawn_worker(k.sel, &k.worker) || !send_request(k, effect) {
			apply(k, {kind = .Lost, generation = effect.generation})
		}
	case .Read, .Cancel:
		if !send_request(k, effect) {apply(k, {kind = .Lost, generation = effect.generation})}
	}
}

// Take whatever the worker has written, without waiting.
@(private)
pump_worker :: proc(k: ^Control) {
	w := &k.worker
	for w.live {
		ready := [1]posix.pollfd{{fd = w.from, events = {.IN}}}
		if posix.poll(raw_data(ready[:]), 1, 0) <= 0 {return}
		frame := mem.ptr_to_bytes(k.reply)
		n := posix.read(w.from, raw_data(frame[w.got:]), c.size_t(int(len(frame)) - w.got))
		if n < 0 && posix.errno() == .EINTR {return}
		if n <= 0 {
			apply(k, {kind = .Lost, generation = w.generation})
			return
		}
		w.got += int(n)
		if w.got < len(frame) {continue}
		w.got = 0
		take_reply(k)
	}
}

@(private)
take_reply :: proc(k: ^Control) {
	r := k.reply
	if r.length != u32(size_of(Wire_Reply)) || u8(r.status) > u8(max(tc.Status)) ||
	   r.view.receipt_count < 0 || r.view.receipt_count > len(r.view.receipts) {
		apply(k, {kind = .Lost, generation = k.worker.generation})
		return
	}
	reading := k.core.pending == .Read
	apply(k, {kind = .Reply, generation = r.generation, request = r.request, status = r.status, target = r.target, head = r.head})
	// Copy the view only when the core accepted this very read.
	if reading && r.status == .Ok && k.core.pending == .None && k.core.link == .Live &&
	   r.generation == k.core.generation && r.request == k.core.request {
		k.view = r.view
		k.redraw = true
	}
}

@(private)
prompt_text :: proc(buf: []u8, k: ^Control) -> string {
	return fmt.bprintf(buf, "Cancel %s run %d rev %d? %s", k.sel.name, k.sel.run_id, k.core.proposal.head.revision,
	                   "y confirm / n back" if k.core.pending == .None else "wait")
}

@(private)
control_notice :: proc(notice: tc.Notice) -> string {
	switch notice {
	case .None:         return ""
	case .Stale:        return "connection lost"
	case .Mismatch:     return "target changed; not rebinding"
	case .Disarmed:     return "cancel not sent"
	case .Not_Eligible: return "nothing to cancel now"
	case .Confirmed:    return "cancel confirmed"
	case .Refused:      return "cancel refused; state changed"
	case .Busy:         return "cancel unavailable; owner busy"
	case .Unknown:      return "cancel outcome unknown; not resent"
	case .Exhausted:    return "session limit; quit and restart"
	}
	return ""
}

@(private)
control_stats_text :: proc(buf: []u8, v: ^host.View, has_view: bool) -> string {
	cause_buf: [CAUSE_BYTES]u8
	phase := "No status yet"
	if has_view {
		phase = WAITING_PHASE if v.has_pending else "Not finished"
		if v.has_terminal {phase = fmt.bprintf(cause_buf[:], "%v", v.terminal.cause)}
	}
	return fmt.bprintf(buf, "%s   receipts %d", phase, v.receipt_count)
}

// Paint the whole control screen. True when an open prompt is completely on it.
@(private)
paint_control :: proc(k: ^Control) -> (prompt_visible: bool) {
	s := &k.screen
	core := &k.core
	v := &k.view
	buf: [input.ROW_BYTES + lc.MAX_NAME]byte
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	ui.line(s, title, fmt.bprintf(buf[:], "Noko   Run %d   revision %d", k.sel.run_id, v.revision) if core.has_view else
	        fmt.bprintf(buf[:], "Noko   Run %d", k.sel.run_id), .Title)
	stats, below := ui.split(rest, .Vertical, 1)
	stats_buf: [CONTROL_STATS_BYTES]u8
	ui.line(s, stats, control_stats_text(stats_buf[:], v, core.has_view), .Accent)
	link, body := ui.split(below, .Vertical, 1)
	switch core.link {
	case .Live:
		ui.line(s, link, "live", .Muted)
	case .Recovering:
		ui.line(s, link, fmt.bprintf(buf[:], "STALE   connecting, attempt %d of %d",
		        max(u64(1), core.attempts + (1 if core.pending == .None else 0)), tc.ATTEMPTS), .Warning)
	case .Offline:
		ui.line(s, link, "STALE   offline; press r", .Warning)
	}
	rows, footer := ui.split(body, .Vertical, max(0, body.h - 1))
	a, b := ui.visible(&k.list, v.receipt_count, rows.h)
	for i in a ..< b {
		ui.list_row(s, rows, k.list, i, receipt_text(buf[:], v, i))
	}
	if v.receipt_count == 0 {ui.line(s, rows, "No receipts", .Muted)}
	#partial switch core.phase {
	case .Armed, .Ready:
		text := prompt_text(buf[:], k)
		ui.line(s, footer, text, .Warning)
		return footer.h > 0 && len(text) <= footer.w
	case .Sending, .Verifying:
		ui.line(s, footer, "cancel pending", .Warning)
	case .Idle:
		if k.keys.focus == .Edit {
			paint_footer(s, footer, &k.keys)
		} else if note := control_notice(core.notice); note != "" {
			ui.line(s, footer, note, .Warning)
		} else if note = notice_text(k.keys.notice); note != "" {
			ui.line(s, footer, note, .Muted)
		} else {
			ui.line(s, footer, CONTROL_HINTS, .Muted)
		}
	}
	return false
}

@(private)
input_waiting :: proc() -> bool {
	ready := [1]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}}
	return posix.poll(raw_data(ready[:]), 1, 0) > 0
}

// One key. False ends the session; quit tells a normal end from a failure.
@(private)
control_key :: proc(k: ^Control, b: u8, now: i64) -> (more, quit: bool) {
	effect, key := input.control_step(&k.keys, b, now)
	switch effect {
	case .Quit:
		apply(k, {kind = .Quit})
		return false, true
	case .Fail:
		return false, false
	case .Down:
		k.list.selected += 1
	case .Up:
		k.list.selected = max(0, k.list.selected - 1)
	case .Find:
		index, found := input.resolve(&k.keys, k.view.receipt_count, {&k.view, row_of})
		if found {k.list.selected = index}
	case .None, .Redraw, .Refresh:
	}
	switch key {
	case .Arm:
		apply(k, {kind = .Arm})
	case .Confirm:
		apply(k, {kind = .Confirm})
	case .Back:
		apply(k, {kind = .Back})
	case .Other:
		apply(k, {kind = .Refresh if effect == .Refresh else .Disturb})
	}
	if effect != .None {k.redraw = true}
	return true, false
}

@(private)
control_loop :: proc(k: ^Control) -> bool {
	keys: [64]byte
	k.redraw = true
	for {
		width, height, ok := tty.size()
		if !ok {return false}
		if k.redraw || width != k.screen.width || height != k.screen.height {
			if !ui.resize(&k.screen, width, height) {return false}
			visible := paint_control(k)
			if !tty.draw(&k.term, &k.screen, true) {return false}
			k.redraw = false
			if k.core.phase == .Armed || k.core.phase == .Ready {
				if !visible {
					apply(k, {kind = .Hidden})
				} else if k.core.phase == .Armed && k.core.pending == .None && !input_waiting() {
					// Keys typed before the prompt appeared are read while it is
					// still unarmed and cannot confirm it.
					apply(k, {kind = .Drawn})
				}
				if k.core.phase == .Ready {k.redraw = false}
			}
		}
		n, read_ok := tty.read(&k.term, keys[:])
		if !read_ok || n < 0 || n > len(keys) {return false}
		now := i64(control_now(k))
		if input.tick(&k.keys, now) == .Fail {return false}
		for b in keys[:n] {
			more, quit := control_key(k, b, now)
			if !more {return quit}
		}
		pump_worker(k)
		apply(k, {kind = .Tick})
		// A prompt held back by queued input is offered again.
		if k.core.phase == .Armed {k.redraw = true}
	}
}

@(private)
write_terminal :: proc(text: string) -> bool {
	return write_exact(posix.STDOUT_FILENO, transmute([]u8)text)
}

// The terminal is restored before the worker is waited for.
@(private)
run_control :: proc(sel: Selection) -> bool {
	// Both buffers exist before the terminal is touched.
	k := new(Control)
	if k == nil {return false}
	defer free(k)
	k.sel = sel
	k.reply = new(Wire_Reply)
	if k.reply == nil {return false}
	defer free(k.reply)
	defer ui.destroy(&k.screen)
	k.start = time.tick_now()
	tc.start(&k.core, 0)
	if !tty.open(&k.term) {return false}
	ok := write_terminal(PASTE_ON)
	if ok {ok = control_loop(k)}
	disabled := write_terminal(PASTE_OFF)
	closed := tty.close(&k.term)
	// An admitted cancel may finish within what is left of its budget. Closing the
	// pipe first stops one that was not admitted yet.
	grace := RETIRE_GRACE_MS
	if k.core.pending == .Cancel {
		now := control_now(k)
		if k.core.deadline > now {grace = int(k.core.deadline - now)}
	}
	reaped := retire_worker(&k.worker, grace)
	return ok && disabled && closed && reaped && !k.cleanup_failed
}

@(private)
control_main :: proc(tail: []string) -> int {
	sel: Selection
	ok := len(tail) > 0 && tail[0] == "--control"
	if ok {sel, ok = parse_selection(tail[1:])}
	if ok {
		for value in ([]string{sel.dir, sel.name, sel.id}) {
			if len(value) == 0 || value[0] == '-' {ok = false}
		}
	}
	if !ok {
		fmt.eprintln(CONTROL_HELP)
		return 2
	}
	loc, lr := lc.resolve(sel.dir, sel.name)
	if lr != .None {
		fmt.eprintln(CONTROL_HELP)
		return 2
	}
	if !tty.available() {
		fmt.eprintln("noko tui: control needs a terminal")
		return 1
	}
	state := lc.open_state(loc)
	if r := lc.reload(&state); r != .None {
		fmt.eprintfln("noko tui: cannot admit the profile: %s", lc.reason_text(r))
		return lc.reason_exit(r)
	}
	// A dead worker must be an error from write, not a signal.
	ignore := transmute(proc "c" (_: posix.Signal))(uintptr(posix.SIG_IGN))
	_ = posix.signal(.SIGPIPE, ignore)
	if !run_control(sel) {
		fmt.eprintln("noko tui: terminal control failed")
		return 1
	}
	return 0
}
