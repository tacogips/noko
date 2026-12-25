#+build darwin
// `noko notion`: the one place that reads HOME and standard input, takes the
// signals and opens the store and the HTTPS client. The connector is
// odin/connectors/notion.
package main

import "base:runtime"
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

@(private = "file")
notion_write :: proc(text: string) -> bool {
	rest := text
	for len(rest) > 0 {
		n, err := os.write_string(os.stdout, rest)
		if err != nil || n <= 0 {return false}
		rest = rest[n:]
	}
	return true
}

// changed: a sign-in or removal that succeeded, which a lost result does not undo.
@(private = "file")
notion_report :: proc(out: ^notion.Sink, code: int, changed := false) -> int {
	if out.failed {
		notion_write(notion.MEMORY_FAILURE)
		return 1
	}
	if notion_write(strings.to_string(out.b)) {return code}
	if changed {
		os.write_string(os.stderr, "noko notion: the account was changed, but the result could not be written. Check with: noko notion auth accounts\n")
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

// The token from a pipe, or typed on a terminal without being shown. The
// terminal is as before when this returns.
@(private = "file")
notion_token :: proc(buffer: []u8) -> (int, bool) {
	if !bool(posix.isatty(0)) {return notion_read(buffer, false)}
	saved: posix.termios
	if posix.tcgetattr(0, &saved) != .OK {return 0, false}
	quiet := saved
	quiet.c_lflag -= {.ECHO}
	// Echo is off before the prompt: the flush must not drop an answer to it.
	if posix.tcsetattr(0, .TCSAFLUSH, &quiet) != .OK {return 0, false}
	os.write_string(os.stderr, "Notion token: ")
	defer {
		posix.tcsetattr(0, .TCSAFLUSH, &saved)
		os.write_string(os.stderr, "\n")
	}
	return notion_read(buffer, true)
}

// 1,024 token bytes, CR and LF, and one byte more to see that it is too long.
@(private = "file")
NOTION_TOKEN_INPUT :: 1027

notion_main :: proc(args: []string) -> int {
	out: notion.Sink
	defer strings.builder_destroy(&out.b)
	token_buffer: [NOTION_TOKEN_INPUT]u8
	code, changed := notion_execute(args, token_buffer[:], &out)
	return notion_report(&out, code, changed)
}

// Runs one command into out, which is already redacted. token_buffer, where a
// token is read, is wiped when this returns: before anything is reported.
// changed says that a sign-in or removal succeeded.
notion_execute :: proc(args: []string, token_buffer: []u8, out: ^notion.Sink) -> (result: int, changed: bool) {
	defer mem.zero_explicit(raw_data(token_buffer), len(token_buffer))
	request, parsed := notion.cli_parse(args)
	if !parsed {return notion_fail(out, .Usage, "Bad arguments. Run: noko notion --help"), false}
	if code, done := notion.cli_refuse(&request, out); done {return code, false}

	// Without SA_RESTART, so that a signal ends a blocked call.
	action: posix.sigaction_t
	action.sa_handler = notion_stop
	posix.sigemptyset(&action.sa_mask)
	// SIGHUP and SIGQUIT too: an ending run must give the terminal back.
	for signal in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGQUIT}) {
		posix.sigaction(signal, &action, nil)
	}
	flowrun.native_ignore_sigpipe()

	token: string // borrows token_buffer
	input: []u8
	defer delete(input)
	switch request.input {
	case .None:
	case .Token:
		n, ok := notion_token(token_buffer)
		if notion_stopped() {return notion_fail(out, .Cancelled, "Cancelled."), false}
		if !ok {return notion_fail(out, .Token_Form, "That is not a Notion integration token."), false}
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
	if app_fd >= 0 {posix.close(posix.FD(app_fd))}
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
	code := notion.cli_run(&env, &request, token, out)
	return code, code == 0 && (request.verb == .Login || request.verb == .Logout)
}
