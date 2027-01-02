#+build darwin
// `noko gmail`: the one place that reads HOME, takes the signals, opens the
// credential store and the two HTTPS clients. The commands themselves are
// odin/connectors/gmailcli.
package main

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import gmailcli "../../connectors/gmailcli"
import gmailwrite "../../connectors/gmailwrite"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
gmail_cancel: transport.Cancel

@(private = "file")
gmail_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&gmail_cancel)
}

@(private = "file")
Gmail_Folder :: struct {
	home: string, // lifetime: borrowed from gmail_main
	path: string, // owned; set by the first successful call
}

// <HOME>/.noko/nokoapp/gmail: ours, exactly mode 0700, never through a link.
// found is false when it does not exist and create is false.
@(private = "file")
gmail_folder :: proc(ctx: rawptr, create: bool) -> (path: string, found, ok: bool) {
	f := (^Gmail_Folder)(ctx)
	app_fd, status := approot.open(f.home, .App, create)
	#partial switch status {
	case .Ready:
	case .Absent:
		return "", false, true
	case:
		return "", false, false
	}
	defer posix.close(posix.FD(app_fd))
	if create && posix.mkdirat(posix.FD(app_fd), "gmail", {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		return "", false, false
	}
	fd := posix.openat(posix.FD(app_fd), "gmail", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		absent := !create && posix.errno() == .ENOENT
		return "", false, absent
	}
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISDIR(info.st_mode) || info.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)info.st_mode) & 0o7777 != 0o700 {
		return "", false, false
	}
	buffer: [approot.MAX_PATH]u8
	app, located := approot.locate(f.home, .App, buffer[:])
	if !located {return "", false, false}
	if f.path == "" {
		joined, err := strings.concatenate({app, "/gmail"})
		if err != nil {return "", false, false}
		f.path = joined
	}
	return f.path, true, true
}

@(private = "file")
gmail_fail :: proc(st: gmail.Status, text: string) -> int {
	out := strings.builder_make(context.temp_allocator)
	err := strings.builder_make(context.temp_allocator)
	code := gmail.write_failure(&out, st)
	if text != "" {gmail.write_whole(&err, "noko gmail: ", text, "\n")}
	return gmailcli.print(&out, &err, code)
}

// Parses and prepares a draft or send command; refused when it cannot run. It
// runs before the signal handlers, so that Ctrl-C ends a wait on stdin.
@(private = "file")
gmail_prepare :: proc(args: []string, prepared: ^gmailwrite.Prepared) -> (code: int, refused: bool) {
	req, st := gmailcli.write_request_of(args)
	trouble: gmailwrite.Trouble
	if st == .Ok {st, trouble = gmailwrite.prepare(req, prepared)}
	if st == .Ok {return 0, false}
	out := strings.builder_make(context.temp_allocator)
	err := strings.builder_make(context.temp_allocator)
	code = gmailcli.write_refused(req, st, trouble, &out, &err)
	return gmailcli.print(&out, &err, code), true
}

gmail_main :: proc(args: []string) -> int {
	// So that a closed pipe is a failed write, which every path below reports.
	flowrun.native_ignore_sigpipe()
	// Usage, help and bad arguments come first and touch nothing.
	if gmailcli.is_help(args) {
		return gmailcli.emit(gmailcli.USAGE, "", 0, false, gmail.fd_sink(posix.STDOUT_FILENO), gmail.fd_sink(posix.STDERR_FILENO))
	}
	// A draft or send command reads and checks its files before anything else.
	route := gmailcli.route(args)
	request: gmail.Request
	// Filled in place and not moved.
	prepared: gmailwrite.Prepared
	defer gmailwrite.prepared_destroy(&prepared)
	mailbox: gmailwrite.Mailbox_Prepared
	defer gmailwrite.mailbox_destroy(&mailbox)
	switch route {
	case .Mailbox:
		if st := gmailcli.prepare_mailbox(args, &mailbox); st != .Ok {
			out, err := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
			code := gmailcli.mailbox_refused(st, &out, &err)
			return gmailcli.print(&out, &err, code)
		}
	case .Write:
		if code, refused := gmail_prepare(args, &prepared); refused {return code}
	case .Read:
		parsed: gmail.Status
		request, parsed = gmailcli.request_of(args)
		if parsed != .Ok {return gmail_fail(parsed, "")}
	}

	// Kept apart from the temporary allocator: it lives for the whole command.
	home := os.get_env("HOME", context.allocator)
	defer delete(home)
	offline := route == .Read && request.op == .Digest

	app_fd, app_status, why := approot.open_explained(home, .App, false)
	if app_fd >= 0 {posix.close(posix.FD(app_fd))}
	#partial switch app_status {
	case .Ready, .Absent:
	case .No_Home:
		return gmail_fail(.Storage, "HOME is not set.")
	case:
		return gmail_fail(.Storage, strings.concatenate({"The folder ", why.part, " under HOME is not usable."}, context.temp_allocator))
	}

	store: auth.Store
	defer auth.close(&store)
	if !offline && app_status == .Ready {
		buffer: [approot.MAX_PATH]u8
		app, ok := approot.locate(home, .App, buffer[:])
		if !ok {return gmail_fail(.Storage, "HOME cannot be used.")}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, false)
		#partial switch st {
		case .Ok:     store = opened
		case .Absent: // no accounts yet, so the lease says Not_Signed_In
		case:
			return gmail_fail(.Storage, strings.concatenate({"The credential store ", root, " is not usable: ", auth.status_text(st)}, context.temp_allocator))
		}
	}

	client, token_client: transport.Client
	defer transport.client_close(&client)
	defer transport.client_close(&token_client)
	if !offline {
		posix.signal(.SIGINT, gmail_stop)
		posix.signal(.SIGTERM, gmail_stop)
		tokens, has_google := registry.find(google.SERVICE)
		mail, has_gmail := registry.find(gmailwrite.MAILBOX_FAMILY if route == .Mailbox else "gmail")
		if !has_google || !has_gmail {return gmail_fail(.Storage, "The connector registry is invalid.")}
		if code := transport.client_open(&token_client, {hosts = tokens.hosts}); code != .None {
			return gmail_fail(.Transport, transport.code_text(code))
		}
		if code := transport.client_open(&client, {hosts = mail.hosts}); code != .None {
			return gmail_fail(.Transport, transport.code_text(code))
		}
	}

	env := google.Env {
		store  = &store,
		client = &token_client,
		cancel = &gmail_cancel,
		now    = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	folder := Gmail_Folder{home = home}
	defer delete(folder.path)
	host := gmailcli.Host {
		google     = &env,
		client     = offline ? nil : &client,
		folder     = gmail_folder,
		ctx        = &folder,
		invocation = 10 * time.Minute,
		request    = 30 * time.Second,
	}
	out := strings.builder_make()
	err := strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	code: int
	switch route {
	case .Read: code = gmailcli.run(&host, request, &out, &err)
	case .Write: code = gmailcli.run_write(&host, &prepared, &out, &err)
	case .Mailbox: code = gmailcli.run_mailbox(&host, &mailbox, &out, &err)
	}
	// An accepted change at Gmail still happened if the receipt fails to print.
	accepted := code == 0 && (route == .Mailbox || (route == .Write && gmailwrite.mutates(prepared.req.op)))
	return gmailcli.print(&out, &err, code, accepted)
}
