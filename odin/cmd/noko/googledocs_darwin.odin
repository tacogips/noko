#+build darwin
// `noko gdocs`: the one place that reads HOME, takes the signals, opens the
// credential store and the two HTTPS clients and writes the output. The command
// itself is odin/connectors/googledocs.
package main

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import googledocs "../../connectors/googledocs"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
gdocs_cancel: transport.Cancel

@(private = "file")
gdocs_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&gdocs_cancel)
}

// Writes all of text; false when the file does not take it.
@(private = "file")
gdocs_write :: proc(file: ^os.File, text: string) -> bool {
	rest := text
	for len(rest) > 0 {
		n, err := os.write_string(file, rest)
		if err != nil || n <= 0 {return false}
		rest = rest[n:]
	}
	return true
}

@(private = "file")
gdocs_fail :: proc(code, text: string) -> int {
	b := strings.builder_make(context.temp_allocator)
	google.write_error(&b, code, text)
	gdocs_write(os.stderr, strings.to_string(b))
	return 1
}

// Writes text and then err, and returns code, or 5 for a success whose text
// was lost.
@(private = "file")
gdocs_finish :: proc(code: int, text: string, err: ^strings.Builder) -> int {
	if !gdocs_write(os.stdout, text) && code == 0 {
		gdocs_fail("OUTPUT_FAILED", "The result could not be written.")
		return 5
	}
	gdocs_write(os.stderr, strings.to_string(err^))
	return code
}

gdocs_main :: proc(args: []string) -> int {
	// Before anything is written, so that a closed pipe is a failed write.
	flowrun.native_ignore_sigpipe()
	// Usage, help and a dry run touch no store and no network.
	request, parsed := googledocs.cli_parse(args)
	out, err: strings.Builder
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	if parsed != .Ok {
		code := googledocs.report_parse(parsed, &err)
		return gdocs_finish(code, strings.to_string(out), &err)
	}
	// The constant itself, which needs no memory to be whole.
	if request.help {return gdocs_finish(0, googledocs.USAGE, &err)}
	if .Dry_Run in request.seen {
		code := googledocs.run(nil, &request, &out, &err)
		return gdocs_finish(code, strings.to_string(out), &err)
	}

	// The store is only read here; `noko google auth login` creates it.
	home := os.get_env("HOME", context.temp_allocator)
	app_fd, app_status, why := approot.open_explained(home, .App, false)
	if app_fd >= 0 {posix.close(posix.FD(app_fd))}
	store: auth.Store
	defer auth.close(&store)
	#partial switch app_status {
	case .Ready:
		buffer: [approot.MAX_PATH]u8
		app, ok := approot.locate(home, .App, buffer[:])
		if !ok {return gdocs_fail("STORE", "HOME cannot be used.")}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, false)
		#partial switch st {
		case .Ok:     store = opened
		case .Absent: // no accounts yet
		case .Unsupported:
			return gdocs_fail("STORE", "Google sign-in is not supported on this system.")
		case:
			return gdocs_fail("STORE", strings.concatenate({"The credential store ", root, " is not usable: ", auth.status_text(st)}, context.temp_allocator))
		}
	case .Absent:
	case .No_Home:
		return gdocs_fail("STORE", "HOME is not set.")
	case:
		return gdocs_fail("STORE", strings.concatenate({"The folder ", why.part, " under HOME is not usable for credentials."}, context.temp_allocator))
	}

	posix.signal(.SIGINT, gdocs_stop)
	posix.signal(.SIGTERM, gdocs_stop)

	signin, signin_found := registry.find(google.SERVICE)
	family, family_found := registry.find("googledocs")
	if !signin_found || !family_found {return gdocs_fail("STORE", "The connector registry is invalid.")}
	token_client, api_client: transport.Client
	if code := transport.client_open(&token_client, {hosts = signin.hosts}); code != .None {
		return gdocs_fail("UNSUPPORTED", transport.code_text(code))
	}
	defer transport.client_close(&token_client)
	if code := transport.client_open(&api_client, {hosts = family.hosts}); code != .None {
		return gdocs_fail("UNSUPPORTED", transport.code_text(code))
	}
	defer transport.client_close(&api_client)

	signin_env := google.Env {
		store = &store,
		client = &token_client,
		cancel = &gdocs_cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	env := googledocs.Env{google = &signin_env, client = &api_client, cancel = &gdocs_cancel}
	code := googledocs.run(&env, &request, &out, &err)
	return gdocs_finish(code, strings.to_string(out), &err)
}
