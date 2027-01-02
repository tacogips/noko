#+build darwin
// `noko storage s3`: the one place that reads HOME, takes the signals, opens
// the credential store and touches the standard streams. The operations are
// odin/connectors/s3.
package main

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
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

// Standard output and error are borrowed from the caller and may be pipes that
// nobody reads. Each write makes its descriptor nonblocking, stays under one
// monotonic deadline and puts the flags and the SIGINT and SIGTERM handlers
// back on every exit. A stalled diagnostic has less time than a result, which
// also gets time for its bytes at the slowest accepted rate.
@(private = "file")
STORAGE_S3_DIAGNOSTIC_TIME :: 10 * time.Second
@(private = "file")
STORAGE_S3_RESULT_TIME :: 30 * time.Second
@(private = "file")
STORAGE_S3_BYTES_PER_SECOND :: 128 << 10
// The longest single wait, so a signal is seen soon after it.
@(private = "file")
STORAGE_S3_STEP_MS :: 100
@(private = "file")
STORAGE_S3_NONBLOCK :: c.int(0x0004)
// Attempts at an interrupted restoration of the flags.
@(private = "file")
STORAGE_S3_RESTORE_TRIES :: 16

// The signal that arrived during a write, or 0. Atomic.
@(private = "file")
storage_s3_latched: i32

@(private = "file")
storage_s3_latch :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&storage_s3_latched, i32(sig))
	transport.cancel(&storage_s3_cancel)
}

@(private = "file")
storage_s3_cancelled :: proc "contextless" () -> bool {
	return sync.atomic_load(&storage_s3_cancel.flag) != 0
}

// All of data on a nonblocking descriptor. A result is not attempted once the
// run is cancelled. A diagnostic is still attempted, but is not waited for.
@(private = "file")
storage_s3_drain :: proc(fd: posix.FD, to: connector_s3.Stream, data: []u8, budget: time.Duration) -> bool {
	start := time.tick_now()
	rest := data
	for len(rest) > 0 {
		left := budget - time.tick_since(start)
		if left <= 0 {return false}
		if to == .Out && storage_s3_cancelled() {return false}
		wrote := posix.write(fd, raw_data(rest), uint(len(rest)))
		if wrote > 0 {
			rest = rest[wrote:]
			continue
		}
		if wrote == 0 {return false}
		#partial switch posix.errno() {
		case .EINTR: // the deadline bounds a storm
		case .EAGAIN:
			if storage_s3_cancelled() {return false}
			waiting := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
			_ = posix.poll(raw_data(waiting[:]), 1, c.int(min(i64(STORAGE_S3_STEP_MS), i64(left / time.Millisecond) + 1)))
		case:
			return false
		}
	}
	return true
}

// Before the input is complete a signal still ends the process as usual: it is
// latched while the flags are changed and raised again once they are back.
@(private = "file")
storage_s3_write :: proc(_: rawptr, to: connector_s3.Stream, data: []u8) -> bool {
	fd: posix.FD = to == .Out ? 1 : 2
	budget := to == .Err ? STORAGE_S3_DIAGNOSTIC_TIME :
		STORAGE_S3_RESULT_TIME + time.Duration(len(data) / STORAGE_S3_BYTES_PER_SECOND) * time.Second
	action: posix.sigaction_t
	action.sa_handler = storage_s3_latch
	posix.sigemptyset(&action.sa_mask)
	signals := [2]posix.Signal{.SIGINT, .SIGTERM}
	previous: [2]posix.sigaction_t
	held: [2]bool
	ok := true
	intrinsics.atomic_store(&storage_s3_latched, 0)
	for sig, i in signals {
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
		ok = flags >= 0 && posix.fcntl(fd, .SETFL, flags | STORAGE_S3_NONBLOCK) >= 0
		if ok {
			ok = storage_s3_drain(fd, to, data, budget)
			restored := false
			for _ in 0 ..< STORAGE_S3_RESTORE_TRIES {
				if posix.fcntl(fd, .SETFL, flags) >= 0 {
					restored = true
					break
				}
				if posix.errno() != .EINTR {break}
			}
			ok &&= restored
		}
	}
	for sig, i in signals {
		if held[i] && posix.sigaction(sig, &previous[i], nil) != .OK {ok = false}
	}
	if latched := intrinsics.atomic_load(&storage_s3_latched); latched != 0 {
		_ = posix.raise(posix.Signal(latched))
	}
	return ok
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
