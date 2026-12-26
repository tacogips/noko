#+test
#+build darwin
package runhost

// The result trace of the root export, on real private result files: the first
// replay records each file's identity, the second has to meet the same files.

import "core:fmt"
import "core:sys/posix"
import "core:testing"

Trace_Dir :: struct {
	root:          string,
	root_fd, host: i32,
	device:        u64,
}

TRACE_HOST :: "h-0000000000000007"
TRACE_A :: "first result"
TRACE_B :: "second result"

trace_dir_open :: proc(t: ^testing.T, d: ^Trace_Dir, buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	d.root_fd, d.host = -1, -1
	d.root = fixture_store(t, buf, "/rh-trace-XXXXXX")
	reason := st_none()
	d.root_fd, d.device, _, reason = walk_root(d.root)
	if !testing.expect_value(t, reason, st_none()) {return false}
	d.host, reason = make_host_dir(d.root_fd, TRACE_HOST)
	return testing.expect_value(t, reason, st_none())
}

trace_dir_close :: proc(d: ^Trace_Dir) {
	close_fd(d.host)
	close_fd(d.root_fd)
}

// Reads the blob of `attempt` through the trace and checks the outcome. A
// refused read leaves no byte in the destination.
trace_read :: proc(t: ^testing.T, trace: ^Result_Trace, attempt: u64, text: string, want: string, what: string) {
	dst: [32]u8
	for &b in dst {b = 0xaa}
	n, reason := trace_reader(trace, test_key(attempt), ref_of(transmute([]u8)text), dst[:len(text)])
	testing.expectf(t, fmt.tprint(reason) == want, "%s: %v, not %s", what, reason, want)
	if want == "None" {
		testing.expectf(t, n == len(text) && string(dst[:n]) == text, "%s: the bytes differ", what)
	} else {
		testing.expectf(t, n == 0, "%s: a refused read reports %d bytes", what, n)
		for b in dst[:len(text)] {testing.expectf(t, b == 0 || b == 0xaa, "%s: bytes stay in the destination", what)}
	}
}

@(test)
a_result_trace_meets_the_same_files_twice :: proc(t: ^testing.T) {
	d: Trace_Dir
	buf: [posix.PATH_MAX + 1]u8
	defer trace_dir_close(&d)
	if !trace_dir_open(t, &d, &buf) {return}
	ctx := Result_Ctx{host_fd = d.host, device = d.device, identity = test_key(1).identity}
	a, b: string = TRACE_A, TRACE_B
	if !testing.expect_value(t, stage_result(&ctx, test_key(1), ref_of(transmute([]u8)a), transmute([]u8)a), st_none()) {return}
	if !testing.expect_value(t, stage_result(&ctx, test_key(2), ref_of(transmute([]u8)b), transmute([]u8)b), st_none()) {return}
	trace, err := new(Result_Trace)
	if !testing.expect(t, err == nil) {return}
	defer free(trace)
	defer result_trace_release(trace)
	trace.inner = ctx

	// A missing file records nothing and keeps the earlier record.
	trace_read(t, trace, 1, a, "None", "first")
	trace_read(t, trace, 3, a, "Missing_Result", "no such file")
	testing.expect(t, trace.n == 1 && !result_trace_complete(trace), "a partial first replay")
	trace_read(t, trace, 2, b, "None", "second")
	testing.expect(t, trace.n == 2 && trace.reads == 2 && !trace.overflow)

	result_trace_verify(trace)
	trace_read(t, trace, 1, a, "None", "first again")
	testing.expect(t, !result_trace_complete(trace), "one result is missing")
	trace_read(t, trace, 2, b, "None", "second again")
	testing.expect(t, result_trace_complete(trace) && trace.reads == 4)
	trace_read(t, trace, 1, a, "Bad_Result", "an extra read")

	result_trace_verify(trace)
	trace_read(t, trace, 2, b, "Bad_Result", "another order")
	testing.expect(t, !result_trace_complete(trace))

	// Rewritten in place: the same inode and bytes, with a modification time
	// forced ten seconds on and witnessed.
	name := result_name(test_key(1), ref_of(transmute([]u8)a))
	path := fmt.ctprintf("%s/%s/%s", d.root, TRACE_HOST, string(name[:]))
	fd := posix.open(path, {.WRONLY})
	if !testing.expect(t, fd >= 0) {return}
	before, after: posix.stat_t
	stated := posix.fstat(fd, &before) == .OK
	wrote := posix.write(fd, raw_data(a), len(a))
	later := before.st_mtim
	later.tv_sec += 10
	times := [2]posix.timespec{{tv_nsec = posix.UTIME_OMIT}, later}
	forced := posix.futimens(fd, &times) == .OK && posix.fstat(fd, &after) == .OK
	closed := posix.close(fd)
	if !testing.expect(t, stated && wrote == len(a) && forced && closed == .OK) {return}
	testing.expect(t, before.st_ino == after.st_ino && before.st_mtim.tv_sec != after.st_mtim.tv_sec, "the time did not change")
	result_trace_verify(trace)
	trace_read(t, trace, 1, a, "Bad_Result", "rewritten in place")
	testing.expect(t, !result_trace_complete(trace))

	// Equal bytes under another inode.
	other := result_name(test_key(2), ref_of(transmute([]u8)b))
	to := fmt.ctprintf("%s/%s/%s", d.root, TRACE_HOST, string(other[:]))
	from := fmt.ctprintf("%s/%s/next", d.root, TRACE_HOST)
	if !testing.expect_value(t, write_immutable(d.host, "next", transmute([]u8)b, d.device), st_none()) {return}
	old, landed: posix.stat_t
	if !testing.expect(t, posix.stat(to, &old) == .OK && posix.rename(from, to) == 0 && posix.stat(to, &landed) == .OK) {return}
	testing.expect(t, old.st_ino != landed.st_ino, "one inode")
	result_trace_verify(trace)
	trace.seen = 1
	trace_read(t, trace, 2, b, "Bad_Result", "replaced by an equal file")

	// A read past the budget is flagged, keeps no descriptor and never
	// completes. The faked count holds no pin of its own.
	result_trace_release(trace)
	for &pin in trace.pins {pin = -1}
	trace.n = len(trace.keys)
	trace_read(t, trace, 1, a, "None", "past the budget")
	testing.expect(t, trace.overflow && trace.n == len(trace.keys))
	result_trace_verify(trace)
	testing.expect(t, trace.overflow && !result_trace_complete(trace))
}

// Pins are counted from the first replay only, released once, and a refused one
// reports IO, keeps nothing and leaves no byte.
@(test)
a_result_trace_releases_every_pin_once :: proc(t: ^testing.T) {
	d: Trace_Dir
	buf: [posix.PATH_MAX + 1]u8
	defer trace_dir_close(&d)
	if !trace_dir_open(t, &d, &buf) {return}
	ctx := Result_Ctx{host_fd = d.host, device = d.device, identity = test_key(1).identity}
	a, b: string = TRACE_A, TRACE_B
	if !testing.expect_value(t, stage_result(&ctx, test_key(1), ref_of(transmute([]u8)a), transmute([]u8)a), st_none()) {return}
	if !testing.expect_value(t, stage_result(&ctx, test_key(2), ref_of(transmute([]u8)b), transmute([]u8)b), st_none()) {return}
	trace, err := new(Result_Trace)
	if !testing.expect(t, err == nil) {return}
	defer free(trace)
	probe: Result_Probe
	// lifetime: the probe is this frame's local and the defer clears the seam.
	root_result_probe = &probe
	defer root_result_probe = nil
	defer result_trace_release(trace)
	trace.inner = ctx

	probe.deny_at = 2
	trace_read(t, trace, 1, a, "None", "first pin")
	trace_read(t, trace, 2, b, "IO", "refused pin")
	testing.expect(t, trace.n == 1 && probe.pinned == 1 && probe.released == 0 && probe.peak == 1)
	held := trace.pins[0]
	probe_stat: posix.stat_t
	testing.expect(t, posix.fstat(posix.FD(held), &probe_stat) == .OK, "the pin is not open")
	result_trace_release(trace)
	testing.expect(t, trace.n == 0 && probe.released == 1)
	result_trace_release(trace)
	testing.expect(t, probe.released == 1, "a second release closes nothing")

	probe = {}
	trace_read(t, trace, 1, a, "None", "first")
	trace_read(t, trace, 2, b, "None", "second")
	result_trace_verify(trace)
	trace_read(t, trace, 1, a, "None", "first again")
	trace_read(t, trace, 2, b, "None", "second again")
	testing.expect(t, probe.pinned == 2 && probe.peak == 2 && probe.released == 0, "the verifying reads pin nothing")
	result_trace_release(trace)
	testing.expect(t, probe.released == 2)
}
