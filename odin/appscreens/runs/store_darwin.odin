#+build darwin
// The production store: the default run folders and the engine's status and
// cancel paths.
package runs_screen

import "core:mem"
import "core:strings"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import runhome "../../runhome"
import runhost "../../runhost"

@(private)
approot_cause_text :: proc "contextless" (cause: approot.Cause) -> string {
	return approot.cause_text(cause)
}

@(private = "file")
numbers :: proc(user: rawptr, home: string, a: mem.Allocator) -> ([]u64, runhome.Failure) {
	return runhome.numbers(home, a)
}

@(private = "file")
inspect :: proc(user: rawptr, home: string, n: u64) -> (runhome.Facts, runhome.Failure) {
	return runhome.inspect(home, n)
}

@(private = "file")
stamp :: proc(user: rawptr, home: string, n: u64) -> Stamp {
	root_buf: [approot.MAX_PATH]u8
	path, ok := runhome.root(home, n, root_buf[:])
	if !ok {return {}}
	digits := "0123456789abcdef"
	name: [16]u8
	for i in 0 ..< 16 {
		name[15 - i] = digits[int((n >> uint(4 * i)) & 15)]
	}
	full: [approot.MAX_PATH + 32]u8
	size := copy(full[:], path)
	size += copy(full[size:], "/")
	size += copy(full[size:], name[:])
	size += copy(full[size:], "/journal")
	full[size] = 0
	st: posix.stat_t
	if posix.lstat(cstring(&full[0]), &st) != .OK {return {}}
	return {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}
}

// status_snapshot sets SIGPIPE to ignore for the process, which the app wants.
@(private = "file")
status :: proc(user: rawptr, home: string, n: u64, report: ^runhost.Report) {
	root_buf: [approot.MAX_PATH]u8
	path, ok := runhome.root(home, n, root_buf[:])
	if !ok {return}
	digits: [runhome.MAX_NAME]u8
	_ = runhost.status_snapshot({"--store", path, "--run-id", runhome.number_text(n, &digits)}, report)
}

// Waits about a second for a live run. A run without an owner gets signal
// handlers for a few milliseconds, then the defaults again.
@(private = "file")
cancel :: proc(user: rawptr, home: string, n: u64) -> Cancel_Code {
	root_buf: [approot.MAX_PATH]u8
	path, ok := runhome.root(home, n, root_buf[:])
	if !ok {return .Unavailable}
	owned, err := strings.clone(path, context.allocator)
	if err != nil {return .Failed}
	switch runhost.pinned_cancel(owned, n, context.allocator) {
	case .Requested: return .Requested
	case .Settled: return .Settled
	case .Unavailable: return .Unavailable
	case .Failed: return .Failed
	}
	return .Failed
}

native_store :: proc() -> Store {
	return Store{numbers = numbers, inspect = inspect, stamp = stamp, status = status, cancel = cancel}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(native_store(), env.home, a)
	return r, ok
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return reader_read((^Reader)(state), full, stop, draft, problem)
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	return reader_act((^Reader)(state), action)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
