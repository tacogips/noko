#+build darwin
// `noko calendar`: the one place that reads HOME, takes the signals, opens the
// store and the two HTTPS clients and writes the answer. The requests are
// odin/connectors/calendar.
package main

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import calendar "../../connectors/calendar"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
calendar_cancel: transport.Cancel

@(private = "file")
calendar_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&calendar_cancel)
}

@(private = "file")
calendar_fail :: proc(code: int, name, text: string) -> int {
	b := strings.builder_make(context.temp_allocator)
	google.write_error(&b, name, text)
	os.write_string(os.stderr, strings.to_string(b))
	return code
}

// The whole text to standard output, over short writes and interrupts.
@(private = "file")
calendar_write :: proc(data: []u8) -> bool {
	n := 0
	for n < len(data) {
		rest: int = len(data) - n
		got := posix.write(posix.STDOUT_FILENO, raw_data(data[n:]), uint(rest))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return false}
		n += int(got)
	}
	return true
}

calendar_main :: proc(args: []string) -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return calendar_fail(1, "STORE", "Out of memory.")}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// Arguments are checked first: help and mistakes touch nothing.
	plan, prepared := calendar.prepare(args, allocator)
	if prepared != .Ok {
		b := strings.builder_make(context.temp_allocator)
		calendar.write_usage_error(&b, prepared)
		os.write_string(os.stderr, strings.to_string(b))
		code, _ := calendar.exit_of(prepared)
		return code
	}
	// A closed reader must be a failed write here, not the end of the process.
	flowrun.native_ignore_sigpipe()
	if plan.help {
		usage := string(calendar.USAGE)
		if !calendar_write(transmute([]u8)usage) {return calendar_fail(5, "TEMPORARY", "output failed")}
		return 0
	}

	home := os.get_env("HOME", context.temp_allocator)
	app_fd, app_status, why := approot.open_explained(home, .App, false)
	if app_fd >= 0 {posix.close(posix.FD(app_fd))}
	store: auth.Store
	defer auth.close(&store)
	#partial switch app_status {
	case .Ready:
		buffer: [approot.MAX_PATH]u8
		app, ok := approot.locate(home, .App, buffer[:])
		if !ok {return calendar_fail(1, "STORE", "HOME cannot be used.")}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, false)
		#partial switch st {
		case .Ok:     store = opened
		case .Absent: // no accounts yet
		case .Unsupported:
			return calendar_fail(1, "STORE", "noko calendar is not supported on this system.")
		case:
			return calendar_fail(1, "STORE", strings.concatenate({"The credential store ", root, " is not usable: ", auth.status_text(st)}, context.temp_allocator))
		}
	case .Absent:
	case .No_Home:
		return calendar_fail(1, "STORE", "HOME is not set.")
	case:
		return calendar_fail(1, "STORE", strings.concatenate({"The folder ", why.part, " under HOME is not usable for credentials."}, context.temp_allocator))
	}

	posix.signal(.SIGINT, calendar_stop)
	posix.signal(.SIGTERM, calendar_stop)

	accounts, a := registry.find(google.SERVICE)
	family, b := registry.find(calendar.SERVICE)
	if !a || !b {return calendar_fail(1, "STORE", "The connector registry is invalid.")}
	sign_in_client: transport.Client
	if code := transport.client_open(&sign_in_client, {hosts = accounts.hosts}); code != .None {
		return calendar_fail(1, "STORE", transport.code_text(code))
	}
	defer transport.client_close(&sign_in_client)
	client: transport.Client
	if code := transport.client_open(&client, {hosts = family.hosts}); code != .None {
		return calendar_fail(1, "STORE", transport.code_text(code))
	}
	defer transport.client_close(&client)

	sign_in := google.Env {
		store = &store,
		client = &sign_in_client,
		cancel = &calendar_cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	// lifetime: env borrows sign_in and client, which live until this returns.
	env := calendar.Env{google_env = &sign_in, client = &client}
	out: [dynamic]u8
	defer delete(out)
	err := strings.builder_make()
	defer strings.builder_destroy(&err)
	code := calendar.run(&env, &plan, allocator, &out, &err)
	os.write_string(os.stderr, strings.to_string(err))
	if !calendar_write(out[:]) {
		// A failed run leaves out empty, so only a success arrives here: Google
		// has accepted a change.
		if calendar.is_change(&plan) {return calendar_fail(7, "CHANGED", calendar.UNREAD_TEXT)}
		return calendar_fail(5, "TEMPORARY", "output failed")
	}
	return code
}
