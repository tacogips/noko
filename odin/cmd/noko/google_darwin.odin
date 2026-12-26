#+build darwin
// `noko google auth`: the one place that reads HOME and the environment, takes
// the signals, opens the store and the HTTPS client and starts the browser.
// The flow itself is odin/connectors/google.
package main

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
google_cancel: transport.Cancel

@(private = "file")
google_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&google_cancel)
}

// Set when a line could not be written, so that no run ends as a success that
// nobody saw.
@(private = "file")
google_unwritten: bool

@(private = "file")
google_line :: proc(fd: posix.FD, text: string) {
	if !gmail.deliver(gmail.fd_sink(fd), text) {google_unwritten = true}
}

// code, or a nonzero one when output was lost.
@(private = "file")
google_exit :: proc(code: int) -> int {
	if !google_unwritten || code != 0 {return code}
	failed, _ := google.exit_of(.Store_Failed)
	return failed
}

@(private = "file")
google_fail :: proc(st: google.Status, text: string) -> int {
	code, name := google.exit_of(st)
	b := strings.builder_make(context.temp_allocator)
	google.write_error(&b, name, text)
	google_line(posix.STDERR_FILENO, strings.to_string(b))
	return code
}

// The client file is the user's own secret: absolute, regular, this user's, no
// group or other bits, never through a link.
@(private = "file")
google_client_file :: proc(path: string, config: ^google.Client_Config) -> (st: google.Status, text: string) {
	missing := strings.concatenate({"There is no client file at ", path, ". Create it in the Google Cloud console: Credentials, OAuth client, type Desktop app."}, context.temp_allocator)
	unsafe := strings.concatenate({"The client file ", path, " must be an absolute path to your own regular file that only you can read. Run: chmod 600 ", path}, context.temp_allocator)
	if !strings.has_prefix(path, "/") {return .Client_Unsafe, unsafe}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() == .ENOENT {return .No_Client, missing}
		return .Client_Unsafe, unsafe
	}
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode) || info.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)info.st_mode) & 0o077 != 0 || info.st_size > google.MAX_CLIENT_FILE {
		return .Client_Unsafe, unsafe
	}
	data := make([]u8, google.MAX_CLIENT_FILE + 1)
	defer {
		mem.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	n := 0
	for n < len(data) {
		room: int = len(data) - n
		got := posix.read(fd, raw_data(data[n:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return .Client_Unsafe, unsafe}
		if got == 0 {break}
		n += int(got)
	}
	switch google.client_parse(data[:n], config) {
	case .None:
		return .Ok, ""
	case .Malformed:
		return .Client_Invalid, strings.concatenate({"The client file ", path, " is not a Google OAuth client file."}, context.temp_allocator)
	case .Redirect:
		return .Client_Redirect, "The client file has no usable redirect address. Register http://127.0.0.1:PORT/PATH for a Web client."
	case .Memory:
		return .Memory, "Out of memory."
	}
	return .Client_Invalid, "The client file could not be read."
}

google_main :: proc(args: []string) -> int {
	// So that a closed pipe is a failed write, which every path below reports.
	flowrun.native_ignore_sigpipe()
	// Usage and help come first and touch nothing.
	request, parsed := google.cli_parse(args)
	if !parsed {
		b := strings.builder_make(context.temp_allocator)
		google.write_error(&b, "USAGE", "Bad arguments. Run: noko google --help")
		google_line(posix.STDERR_FILENO, strings.to_string(b))
		return 2
	}
	if request.verb == .Help {
		google_line(posix.STDOUT_FILENO, google.USAGE)
		return google_exit(0)
	}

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
		if !ok {return google_fail(.Store_Failed, "HOME cannot be used.")}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, login)
		#partial switch st {
		case .Ok:     store = opened
		case .Absent: // no accounts yet
		case .Unsupported:
			return google_fail(.Unsupported, "Google sign-in is not supported on this system.")
		case:
			return google_fail(.Store_Failed, strings.concatenate({"The credential store ", root, " is not usable: ", auth.status_text(st)}, context.temp_allocator))
		}
	case .Absent:
	case .No_Home:
		return google_fail(.Store_Failed, "HOME is not set.")
	case:
		return google_fail(.Store_Failed, strings.concatenate({"The folder ", why.part, " under HOME is not usable for credentials."}, context.temp_allocator))
	}

	config: google.Client_Config
	defer google.client_destroy(&config)
	if login {
		path := request.client_file
		if path == "" {path = os.get_env("NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH", context.temp_allocator)}
		if path == "" {path = strings.concatenate({home, "/.noko/nokoapp/google-client.json"}, context.temp_allocator)}
		if st, text := google_client_file(path, &config); st != .Ok {return google_fail(st, text)}
	}

	posix.signal(.SIGINT, google_stop)
	posix.signal(.SIGTERM, google_stop)

	family, found := registry.find(google.SERVICE)
	if !found {return google_fail(.Store_Failed, "The connector registry is invalid.")}
	client: transport.Client
	if code := transport.client_open(&client, {hosts = family.hosts}); code != .None {
		return google_fail(.Unsupported, transport.code_text(code))
	}
	defer transport.client_close(&client)

	env := google.Env {
		store = &store,
		client = &client,
		cancel = &google_cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
		open = proc(_: rawptr, url: string) -> bool {return google.launch("/usr/bin/osascript", url)},
		say = proc(_: rawptr, line: string) {
			google_line(posix.STDERR_FILENO, line)
			google_line(posix.STDERR_FILENO, "\n")
		},
	}
	out := strings.builder_make()
	err := strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	code := google.cli_run(&env, &request, &config, &out, &err)
	google_line(posix.STDOUT_FILENO, strings.to_string(out))
	if google_unwritten {
		google_line(posix.STDERR_FILENO, "noko google: The result could not be written. Check with: noko google auth accounts\n")
	}
	google_line(posix.STDERR_FILENO, strings.to_string(err))
	return google_exit(code)
}
