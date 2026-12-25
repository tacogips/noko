#+build darwin
// `noko storage s3`: the one place that reads HOME, takes the signals, opens
// the credential store and touches the standard streams. The operations are
// odin/connectors/s3.
package main

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import connector_s3 "../../connectors/s3"
import transport "../../connectors/transport"
import flowrun "../../flowrun"

@(private = "file")
storage_s3_cancel: transport.Cancel

@(private = "file")
storage_s3_stop :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&storage_s3_cancel)
}

// One read that is repeated after a signal. False on failure; n 0 is the end.
@(private = "file")
storage_s3_read :: proc(into: []u8) -> (n: int, ok: bool) {
	for {
		got := posix.read(0, raw_data(into), uint(len(into)))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return 0, false}
		return int(got), true
	}
}

// The key file holds a secret: not typed text, where it would be shown, and not
// a file that others can read.
@(private = "file")
storage_s3_credential :: proc(limit: int, out: ^[dynamic]u8) -> connector_s3.Input {
	if posix.isatty(0) {return .Unsafe}
	info: posix.stat_t
	if posix.fstat(0, &info) != .OK {return .Failed}
	if posix.S_ISREG(info.st_mode) &&
	   (info.st_uid != posix.geteuid() || u32(transmute(posix._mode_t)info.st_mode) & 0o077 != 0) {
		return .Unsafe
	}
	// One block that never grows, so the caller can zero every byte of it.
	if resize(out, limit + 1) != nil {return .Memory}
	n := 0
	for n < limit + 1 {
		got, ok := storage_s3_read(out[n:])
		if !ok {return .Failed}
		if got == 0 {break}
		n += got
	}
	if n > limit {return .Too_Large}
	// Shrinking keeps the block.
	_ = resize(out, n)
	return .Ok
}

@(private = "file")
storage_s3_body :: proc(limit: int, out: ^[dynamic]u8) -> connector_s3.Input {
	info: posix.stat_t
	if posix.fstat(0, &info) != .OK {return .Failed}
	// A redirected file names its size: refuse early and allocate once.
	if posix.S_ISREG(info.st_mode) && info.st_size > 0 {
		at := posix.lseek(0, 0, .CUR)
		if at >= 0 && info.st_size > at {
			left := i64(info.st_size - at)
			if left > i64(limit) {return .Too_Large}
			if reserve(out, int(left)) != nil {return .Memory}
		}
	}
	chunk: [64 * 1024]u8
	for {
		got, ok := storage_s3_read(chunk[:])
		if !ok {return .Failed}
		if got == 0 {return .Ok}
		if got > limit - len(out) {return .Too_Large}
		added, err := append(out, ..chunk[:got])
		if err != nil || added != got {return .Memory}
	}
}

@(private = "file")
storage_s3_write :: proc(_: rawptr, to: connector_s3.Stream, data: []u8) -> bool {
	fd: posix.FD = to == .Out ? 1 : 2
	rest := data
	for len(rest) > 0 {
		wrote := posix.write(fd, raw_data(rest), uint(len(rest)))
		if wrote < 0 && posix.errno() == .EINTR {continue}
		if wrote <= 0 {return false}
		rest = rest[wrote:]
	}
	return true
}

storage_s3_main :: proc(args: []string) -> int {
	env := connector_s3.Env {
		cancel = &storage_s3_cancel,
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
		connect = proc(_: rawptr, client: ^transport.Client, hosts: []string) -> transport.Code {
			return transport.client_open(client, {hosts = hosts})
		},
		input = proc(_: rawptr, credential: bool, limit: int, out: ^[dynamic]u8) -> connector_s3.Input {
			return credential ? storage_s3_credential(limit, out) : storage_s3_body(limit, out)
		},
		// Before this a signal ends the process as usual, also while it waits
		// for input.
		armed = proc(_: rawptr) {
			posix.signal(.SIGINT, storage_s3_stop)
			posix.signal(.SIGTERM, storage_s3_stop)
		},
		write = storage_s3_write,
	}
	flowrun.native_ignore_sigpipe()
	// Usage and help come first and touch nothing.
	request, parsed := connector_s3.parse(args)
	if !parsed {return connector_s3.write_error(&env, .Usage)}
	if request.verb == .Help {return connector_s3.run(&env, &request)}

	login := request.verb == .Login
	home := os.get_env("HOME", context.temp_allocator)
	app_fd, app_status, _ := approot.open_explained(home, .App, login)
	if app_fd >= 0 {posix.close(posix.FD(app_fd))}
	store: auth.Store
	defer auth.close(&store)
	#partial switch app_status {
	case .Ready:
		buffer: [approot.MAX_PATH]u8
		app, located := approot.locate(home, .App, buffer[:])
		if !located {return connector_s3.write_error(&env, .Store_Failed)}
		root := strings.concatenate({app, "/credentials"}, context.temp_allocator)
		opened, st := auth.open(root, login)
		#partial switch st {
		case .Ok:
			store = opened
		case .Absent: // no accounts yet
		case .Unsupported:
			return connector_s3.write_error(&env, .Unsupported)
		case:
			return connector_s3.write_error(&env, .Store_Failed)
		}
	case .Absent: // no accounts yet
	case:
		return connector_s3.write_error(&env, .Store_Failed)
	}
	env.store = &store
	return connector_s3.run(&env, &request)
}
