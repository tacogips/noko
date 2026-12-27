#+build darwin
// `noko notion`: the one place that reads HOME and standard input, takes the
// signals and opens the store and the HTTPS client. The connector is
// odin/connectors/notion.
package main

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import notion "../../connectors/notion"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
notion_cancel: transport.Cancel

@(private = "file")
notion_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&notion_cancel)
}

@(private = "file")
notion_stopped :: proc() -> bool {
	return sync.atomic_load(&notion_cancel.flag) != 0
}

// Standard output and error may be pipes that nobody reads, so a write makes
// its descriptor nonblocking, stays under one monotonic budget and puts the
// flags and the signal handlers back on every exit. The result gets time for
// its bytes at the slowest accepted rate, a diagnostic or a prompt less.
@(private = "file")
NOTION_RESULT_TIME :: 30 * time.Second
@(private = "file")
NOTION_DIAGNOSTIC_TIME :: 10 * time.Second
@(private = "file")
NOTION_BYTES_PER_SECOND :: 128 << 10
// The longest single wait, so a signal is seen soon after it.
@(private = "file")
NOTION_STEP_MS :: 100
@(private = "file")
NOTION_NONBLOCK :: c.int(0x0004)
// Attempts at an interrupted change of the flags or the terminal.
@(private = "file")
NOTION_SET_TRIES :: 16

// The signals of a run. SIGHUP and SIGQUIT too: an ending run must give the
// terminal back.
@(private = "file")
NOTION_SIGNALS := [4]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGQUIT}

// The signal that arrived during a write, or 0. Atomic.
@(private = "file")
notion_latched: i32

@(private = "file")
notion_latch :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&notion_latched, i32(sig))
	transport.cancel(&notion_cancel)
}

// All of data on a nonblocking descriptor. A signal that arrives while the
// reader is stalled ends the wait. One that came before the write does not,
// so that "Cancelled." is still delivered.
@(private = "file")
notion_drain :: proc(fd: posix.FD, data: []u8, budget: time.Duration) -> bool {
	cancelled := notion_stopped()
	start := time.tick_now()
	rest := data
	for len(rest) > 0 {
		left := budget - time.tick_since(start)
		if left <= 0 {return false}
		wrote := posix.write(fd, raw_data(rest), uint(len(rest)))
		if wrote > 0 {
			rest = rest[wrote:]
			continue
		}
		if wrote == 0 {return false}
		#partial switch posix.errno() {
		case .EINTR: // the budget bounds a storm
		case .EAGAIN:
			if !cancelled && notion_stopped() {return false}
			waiting := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
			_ = posix.poll(raw_data(waiting[:]), 1, c.int(min(i64(NOTION_STEP_MS), i64(left / time.Millisecond) + 1)))
		case:
			return false
		}
	}
	return true
}

@(private = "file")
notion_flags :: proc(fd: posix.FD, flags: c.int) -> bool {
	for _ in 0 ..< NOTION_SET_TRIES {
		if posix.fcntl(fd, .SETFL, flags) >= 0 {return true}
		if posix.errno() != .EINTR {return false}
	}
	return false
}

// A signal is latched while the flags are changed and raised again once they
// are back, so that before the handlers of a run it still ends the process.
@(private = "file")
notion_write :: proc(fd: posix.FD, text: string, budget: time.Duration) -> bool {
	action: posix.sigaction_t
	action.sa_handler = notion_latch
	posix.sigemptyset(&action.sa_mask)
	previous: [len(NOTION_SIGNALS)]posix.sigaction_t
	held: [len(NOTION_SIGNALS)]bool
	ok := true
	intrinsics.atomic_store(&notion_latched, 0)
	for sig, i in NOTION_SIGNALS {
		if posix.sigaction(sig, nil, &previous[i]) != .OK {
			ok = false
			break
		}
		// An ignored signal stays ignored.
		if transmute(uintptr)previous[i].sa_handler == 1 {continue}
		if posix.sigaction(sig, &action, nil) != .OK {
			ok = false
			break
		}
		held[i] = true
	}
	if ok {
		flags := posix.fcntl(fd, .GETFL)
		ok = flags >= 0 && notion_flags(fd, flags | NOTION_NONBLOCK)
		if ok {
			ok = notion_drain(fd, transmute([]u8)text, budget)
			restored := notion_flags(fd, flags)
			ok &&= restored
		}
	}
	for sig, i in NOTION_SIGNALS {
		if held[i] && posix.sigaction(sig, &previous[i], nil) != .OK {ok = false}
	}
	if latched := intrinsics.atomic_load(&notion_latched); latched != 0 {
		_ = posix.raise(posix.Signal(latched))
	}
	return ok
}

@(private = "file")
notion_result :: proc(text: string) -> bool {
	budget := NOTION_RESULT_TIME + time.Duration(len(text) / NOTION_BYTES_PER_SECOND) * time.Second
	return notion_write(1, text, budget)
}

// changed: a sign-in or removal that succeeded, which a lost result does not undo.
@(private = "file")
notion_report :: proc(out: ^notion.Sink, code: int, changed := false) -> int {
	if out.failed {
		notion_result(notion.MEMORY_FAILURE)
		return 1
	}
	if notion_result(strings.to_string(out.b)) {return code}
	if changed {
		notion_write(2, "noko notion: the account was changed, but the result could not be written. Check with: noko notion auth accounts\n", NOTION_DIAGNOSTIC_TIME)
	}
	return 1
}

@(private = "file")
notion_fail :: proc(out: ^notion.Sink, st: notion.Status, text: string) -> int {
	code, name := notion.exit_of(st)
	notion.put(out, `{"data":null,"errors":[{"code":`)
	notion.quote(out, name)
	notion.put(out, `,"message":`)
	notion.quote(out, text)
	notion.put(out, `}],"ok":false}`, "\n")
	return code
}

// Reads standard input into buffer while looking for a signal. A token on a
// terminal ends at the first newline. False when cancelled, on a read failure
// or when the buffer is full.
@(private = "file")
notion_read :: proc(buffer: []u8, one_line: bool) -> (int, bool) {
	n := 0
	for n < len(buffer) {
		if notion_stopped() {return n, false}
		waiting := [1]posix.pollfd{{fd = 0, events = {.IN}}}
		ready := posix.poll(raw_data(waiting[:]), 1, 100)
		if ready == 0 {continue}
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return n, false
		}
		room := len(buffer) - n
		got := posix.read(0, raw_data(buffer[n:]), uint(room))
		if got < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN {continue}
			return n, false
		}
		if got == 0 {return n, true}
		n += int(got)
		if one_line && buffer[n - 1] == '\n' {return n, true}
	}
	return n, false
}

// The signal and terminal calls of a run, so that a test can refuse each one.
// The zero value of a member is the real call.
// lifetime: ctx is the caller's and outlives the one notion_execute.
@(private)
Notion_Terminal :: struct {
	ctx:      rawptr,
	signals:  proc(ctx: rawptr) -> bool,
	terminal: proc(ctx: rawptr) -> bool, // standard input is a terminal
	get:      proc(ctx: rawptr, attributes: ^posix.termios) -> bool,
	set:      proc(ctx: rawptr, attributes: ^posix.termios) -> posix.Errno,
	prompt:   proc(ctx: rawptr, text: string) -> bool,
	read:     proc(ctx: rawptr, buffer: []u8, one_line: bool) -> (int, bool),
}

@(private = "file")
Notion_Token :: enum u8 {
	Unreadable,
	Read,
	No_Terminal, // nothing was read
	Not_Restored, // the terminal keeps the changed settings
}

// Without SA_RESTART, so that a signal ends a blocked call.
@(private = "file")
notion_signals :: proc(ops: Notion_Terminal) -> bool {
	if ops.signals != nil {return ops.signals(ops.ctx)}
	action: posix.sigaction_t
	action.sa_handler = notion_stop
	posix.sigemptyset(&action.sa_mask)
	for signal in NOTION_SIGNALS {
		if posix.sigaction(signal, &action, nil) != .OK {return false}
	}
	return true
}

// Changes the terminal without waiting for its output and drops unread input.
@(private = "file")
notion_set :: proc(ops: Notion_Terminal, attributes: ^posix.termios) -> bool {
	for _ in 0 ..< NOTION_SET_TRIES {
		failure: posix.Errno
		if ops.set != nil {
			failure = ops.set(ops.ctx, attributes)
		} else if posix.tcsetattr(0, .TCSANOW, attributes) != .OK || posix.tcflush(0, .TCIFLUSH) != .OK {
			failure = posix.errno()
		}
		if failure == .NONE {return true}
		if failure != .EINTR {return false}
	}
	return false
}

@(private = "file")
notion_prompt :: proc(ops: Notion_Terminal, text: string) -> bool {
	if ops.prompt != nil {return ops.prompt(ops.ctx, text)}
	return notion_write(2, text, NOTION_DIAGNOSTIC_TIME)
}

@(private = "file")
notion_input :: proc(ops: Notion_Terminal, buffer: []u8, one_line: bool) -> (int, bool) {
	if ops.read != nil {return ops.read(ops.ctx, buffer, one_line)}
	return notion_read(buffer, one_line)
}

// The token from a pipe, or typed on a terminal without being shown. The
// terminal is as before when this returns, unless the result is Not_Restored.
@(private = "file")
notion_token :: proc(ops: Notion_Terminal, buffer: []u8) -> (int, Notion_Token) {
	terminal := ops.terminal != nil ? ops.terminal(ops.ctx) : bool(posix.isatty(0))
	if !terminal {
		n, ok := notion_input(ops, buffer, false)
		return n, ok ? .Read : .Unreadable
	}
	saved: posix.termios
	got := ops.get != nil ? ops.get(ops.ctx, &saved) : posix.tcgetattr(0, &saved) == .OK
	if !got {return 0, .No_Terminal}
	quiet := saved
	quiet.c_lflag -= {.ECHO}
	// Echo is off before the prompt: the flush must not drop an answer to it.
	if !notion_set(ops, &quiet) {
		// A part of the change may have been applied.
		return 0, notion_set(ops, &saved) ? .No_Terminal : .Not_Restored
	}
	n: int
	ok: bool
	prompted := notion_prompt(ops, "Notion token: ")
	if prompted {n, ok = notion_input(ops, buffer, true)}
	// Before anything more is written.
	if !notion_set(ops, &saved) {return n, .Not_Restored}
	if !prompted {return 0, .No_Terminal}
	notion_prompt(ops, "\n")
	return n, ok ? .Read : .Unreadable
}

// 1,024 token bytes, CR and LF, and one byte more to see that it is too long.
@(private = "file")
NOTION_TOKEN_INPUT :: 1027

notion_main :: proc(args: []string) -> int {
	// A lost reader is an error of the write, also for help.
	flowrun.native_ignore_sigpipe()
	out: notion.Sink
	defer strings.builder_destroy(&out.b)
	token_buffer: [NOTION_TOKEN_INPUT]u8
	code, changed := notion_execute(args, token_buffer[:], &out)
	return notion_report(&out, code, changed)
}

// Runs one command into out, which is already redacted. token_buffer, where a
// token is read, is wiped when this returns: before anything is reported.
// changed says that a sign-in or removal succeeded.
notion_execute :: proc(args: []string, token_buffer: []u8, out: ^notion.Sink, ops := Notion_Terminal{}) -> (result: int, changed: bool) {
	defer mem.zero_explicit(raw_data(token_buffer), len(token_buffer))
	request, parsed := notion.cli_parse(args)
	if !parsed {return notion_fail(out, .Usage, "Bad arguments. Run: noko notion --help"), false}
	if code, done := notion.cli_refuse(&request, out); done {return code, false}

	// Before the terminal is touched: without them a signal would leave it silent.
	if !notion_signals(ops) {return notion_fail(out, .Unsupported, "Signals cannot be handled."), false}

	token: string // borrows token_buffer
	input: []u8
	defer delete(input)
	switch request.input {
	case .None:
	case .Token:
		n, state := notion_token(ops, token_buffer)
		if notion_stopped() {return notion_fail(out, .Cancelled, "Cancelled."), false}
		switch state {
		case .Unreadable:
			return notion_fail(out, .Token_Form, "That is not a Notion integration token."), false
		case .No_Terminal:
			return notion_fail(out, .Unsupported, "The terminal cannot be used to type the token."), false
		case .Not_Restored:
			return notion_fail(out, .Unsupported, "The terminal could not be restored. Nothing was stored."), false
		case .Read:
		}
		token = strings.trim_right(string(token_buffer[:n]), "\r\n ")
	case .Json:
		err: runtime.Allocator_Error
		input, err = make([]u8, notion.input_limit(&request) + 1)
		if err != nil {return notion_fail(out, .Memory, "Out of memory."), false}
		n, ok := notion_read(input, false)
		if notion_stopped() {return notion_fail(out, .Cancelled, "Cancelled."), false}
		if !ok {return notion_fail(out, .Invalid_Argument, "Invalid input. Run: noko notion --help"), false}
		request.json = string(input[:n])
	}
	if code, done := notion.cli_check(&request, token, out); done {return code, false}

	// Only login creates folders.
	login := request.verb == .Login
	home := os.get_env("HOME", context.temp_allocator)
	app_fd, app_status, why := approot.open_explained(home, .App, login)
	root: notion.Checkpoint_Root
	if request.checkpoint && app_fd >= 0 {
		// lifetime: home and the descriptor stay live until the synchronous command returns.
		root = {true, i32(app_fd), &home, notion_revalidate_root}
	} else if app_fd >= 0 {
		posix.close(posix.FD(app_fd))
	}
	code, updated := notion_with_root(&request, token, out, home, root, app_status, why)
	if root.present && posix.close(posix.FD(root.fd)) != .OK && code == 0 {
		clear(&out.b.buf)
		return notion_fail(out, .Checkpoint_Store, "The local publish checkpoint could not be closed."), false
	}
	return code, updated
}

@(private = "file")
notion_revalidate_root :: proc(ctx: rawptr, fd: i32) -> bool {
	named, status, _ := approot.open_explained((^string)(ctx)^, .App, false)
	if status != .Ready || named < 0 {return false}
	held, seen: posix.stat_t
	ok := posix.fstat(posix.FD(fd), &held) == .OK && posix.fstat(posix.FD(named), &seen) == .OK &&
		held.st_dev == seen.st_dev && held.st_ino == seen.st_ino &&
		seen.st_uid == posix.geteuid() && u32(transmute(posix._mode_t)seen.st_mode) == 0o040700
	return posix.close(posix.FD(named)) == .OK && ok
}

@(private = "file")
notion_with_root :: proc(request: ^notion.Request, token: string, out: ^notion.Sink, home: string,
	root: notion.Checkpoint_Root, app_status: approot.Status, why: approot.Refusal) -> (int, bool) {
	login := request.verb == .Login
	store: auth.Store
	defer auth.close(&store)
	#partial switch app_status {
	case .Ready:
		buffer: [approot.MAX_PATH]u8
		app, ok := approot.locate(home, .App, buffer[:])
		if !ok {return notion_fail(out, .Store_Failed, "HOME cannot be used."), false}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, login)
		#partial switch st {
		case .Ok:     store = opened
		case .Absent: // no accounts yet
		case .Unsupported:
			return notion_fail(out, .Unsupported, "Notion is not supported on this system."), false
		case:
			return notion_fail(out, .Store_Failed, strings.concatenate({"The credential store ", root, " is not usable: ", auth.status_text(st)}, context.temp_allocator)), false
		}
	case .Absent:
	case .No_Home:
		return notion_fail(out, .Store_Failed, "HOME is not set."), false
	case:
		return notion_fail(out, .Store_Failed, strings.concatenate({"The folder ", why.part, " under HOME is not usable for credentials."}, context.temp_allocator)), false
	}

	client: transport.Client
	defer transport.client_close(&client) // after cli_run destroyed every response
	if request.verb == .Read || request.verb == .Write || request.verb == .Login {
		family, found := registry.find(notion.SERVICE)
		if !found {return notion_fail(out, .Store_Failed, "The connector registry is invalid."), false}
		if code := transport.client_open(&client, {hosts = family.hosts}); code != .None {
			return notion_fail(out, .Unsupported, transport.code_text(code)), false
		}
	}
	env := notion.Env {
		store = &store,
		client = &client,
		cancel = &notion_cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	env.checkpoint_root = root
	code := notion.cli_run(&env, request, token, out)
	return code, code == 0 && (request.verb == .Login || request.verb == .Logout)
}
