#+build darwin
package containerrun

// The engine client on macOS: the trust rule of the runner, the checks before a
// start, one start and the removal. Every command goes through commandrun.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import cr "../commandrun"
import ops "../containerops"

foreign import statvfs_libc "system:c"

// fsblkcnt_t is 32 bits wide on Darwin.
@(private)
Statvfs :: struct {
	f_bsize, f_frsize:                                        u64,
	f_blocks, f_bfree, f_bavail, f_files, f_ffree, f_favail: u32,
	f_fsid, f_flag, f_namemax:                                u64,
}

@(default_calling_convention = "c")
foreign statvfs_libc {
	@(private, link_name = "statvfs")
	statvfs_of :: proc(path: cstring, buf: ^Statvfs) -> i32 ---
}

Reason :: enum u8 {
	None, Runner_Untrusted, Storage_Low, Storage_Config, Engine_Unavailable,
	Engine_Limits, Image_Missing, Image_Unsupported, Out_Of_Memory, Io,
	Cancelled, // the caller's stop was seen and the probe's guard was joined
}

// The caller's stop, asked before every probe and while one runs. The zero
// value never stops.
// lifetime: ctx is the caller's and outlives the probes.
Stop :: struct {stopped: cr.Cancel_Check, ctx: rawptr}

// One engine and image a start needs. id is filled by probe_images.
Probe :: struct {engine: Engine, image: string, id: [IMAGE_ID_BYTES]u8}

// The time the engine probes of one admission share: PROBE_MS once, counted
// from the first of them. The zero value has not started and reads the native
// monotonic clock. A lost or reversed clock and an expiry spend it for good.
// lifetime: ctx is the caller's and outlives the probes.
Allowance :: struct {
	now:            proc(ctx: rawptr) -> u64, // monotonic ms, zero when unread; nil is native
	ctx:            rawptr,
	last, deadline: u64,
	started, spent: bool,
}

@(private)
monotonic_ms :: proc() -> u64 {
	ts: posix.timespec
	if posix.clock_gettime(.MONOTONIC, &ts) != .OK || ts.tv_sec < 0 || ts.tv_nsec < 0 {return 0}
	seconds := u64(ts.tv_sec)
	if seconds > max(u64) / 1000 - 1 {return 0}
	return seconds * 1000 + u64(ts.tv_nsec) / 1_000_000
}

// The milliseconds left, at least one, or false once nothing is.
@(private)
allowance_left :: proc(a: ^Allowance) -> (left: u64, ok: bool) {
	if a.spent {return 0, false}
	now := monotonic_ms() if a.now == nil else a.now(a.ctx)
	if !a.started && now != 0 && now <= max(u64) - PROBE_MS {
		a.started, a.last, a.deadline = true, now, now + PROBE_MS
	}
	if !a.started || now < a.last || now >= a.deadline {
		a.spent = true
		return 0, false
	}
	a.last = now
	return a.deadline - now, true
}

// The runner's view of an allowance.
// lifetime: ctx is the ^Allowance that ask lends for one command.
@(private)
allowance_budget :: proc(ctx: rawptr) -> (u64, bool) {
	return allowance_left((^Allowance)(ctx))
}

// commandrun.run, or a test's fake of it.
Command :: #type proc(guard: string, r: cr.Request, l: cr.Limits, cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator) -> (cr.End, cr.Run_Status)

@(private)
stop_requested :: proc(s: Stop) -> bool {
	return s.stopped != nil && s.stopped(s.ctx)
}

// A private empty client configuration directory, so that no credential helper
// or context of the user is read.
Config_Dir :: struct {path: [1100]u8, n: int}

@(private)
DEFAULT_MINIMUM_FREE_MIB :: 1024
@(private)
MAX_MINIMUM_FREE_MIB :: 1048576
@(private)
ANSWER_BYTES :: 4096
@(private)
PROBE_MS :: 10000
@(private)
REMOVE_MS :: 5000

// mkdtemp with mode 0700 below TMPDIR, or /tmp when it is not absolute.
config_open :: proc(d: ^Config_Dir) -> bool {
	d^ = {}
	base := "/tmp"
	if value := posix.getenv("TMPDIR"); value != nil {
		if text := string(value); len(text) > 0 && text[0] == '/' {base = text}
	}
	for len(base) > 1 && base[len(base) - 1] == '/' {base = base[:len(base) - 1]}
	TAIL :: "/noko-container-XXXXXX"
	template: [1100]u8
	if len(base) + len(TAIL) >= len(template) {return false}
	n := copy(template[:], base)
	n += copy(template[n:], TAIL)
	if posix.mkdtemp(raw_data(template[:])) == nil {return false}
	copy(d.path[:], template[:n])
	d.n = n
	return true
}

// Removes the directory only when it is empty. Twice is harmless.
config_close :: proc(d: ^Config_Dir) {
	if d.n > 0 {
		_ = posix.rmdir(cstring(raw_data(d.path[:])))
	}
	d^ = {}
}

@(private)
stat_of :: proc(path: string) -> (s: posix.stat_t, ok: bool) {
	buf: [cr.MAX_PATH + 1]u8
	if len(path) == 0 || len(path) > cr.MAX_PATH {return {}, false}
	copy(buf[:], path)
	if posix.lstat(cstring(raw_data(buf[:])), &s) != .OK {return {}, false}
	return s, true
}

// The resolved program: a regular executable file of root or this user that
// nobody else may write, in directories with the same property. The result is
// allocated from a and published only when reason is None. Every refusal of the
// path is Runner_Untrusted; only the failed copy of an admitted path is
// Out_Of_Memory.
trusted_runner :: proc(path: string, a: mem.Allocator) -> (resolved: string, reason: Reason) {
	if len(path) == 0 || len(path) > cr.MAX_PATH || path[0] != '/' {return "", .Runner_Untrusted}
	request: [cr.MAX_PATH + 1]u8
	copy(request[:], path)
	real: [posix.PATH_MAX + 1]u8
	if posix.realpath(cstring(raw_data(request[:])), raw_data(real[:])) == nil {return "", .Runner_Untrusted}
	full := string(cstring(raw_data(real[:])))
	me := u32(posix.geteuid())
	info, found := stat_of(full)
	if !found {return "", .Runner_Untrusted}
	mode := u32(transmute(posix._mode_t)info.st_mode)
	uid := u32(info.st_uid)
	if mode & 0o170000 != 0o100000 || mode & 0o111 == 0 || mode & 0o6022 != 0 || uid != 0 && uid != me {
		return "", .Runner_Untrusted
	}
	for end := len(full) - 1; end >= 0; end -= 1 {
		if full[end] != '/' {continue}
		parent := full[:max(end, 1)]
		dir, present := stat_of(parent)
		if !present {return "", .Runner_Untrusted}
		dir_mode := u32(transmute(posix._mode_t)dir.st_mode)
		owner, group := u32(dir.st_uid), u32(dir.st_gid)
		if dir_mode & 0o170000 != 0o040000 || owner != 0 && owner != me || dir_mode & 0o002 != 0 ||
		   dir_mode & 0o020 != 0 && group != 0 && group != 80 {
			return "", .Runner_Untrusted
		}
	}
	owned, err := strings.clone(full, a)
	if err != nil {return "", .Out_Of_Memory}
	return owned, .None
}

// Enough free space on the volume of path. NOKO_CONTAINER_MIN_FREE_MIB sets the
// minimum; zero clears it elsewhere and is refused here.
check_storage :: proc(path: string) -> Reason {
	minimum: u64 = DEFAULT_MINIMUM_FREE_MIB
	if value := posix.getenv(ops.ENV_MINIMUM); value != nil {
		policy := ops.policy_default()
		if !ops.policy_apply_env(&policy, .Minimum_Free, string(value)) {return .Storage_Config}
		set, has := policy.minimum_free_mib.?
		if !has || set > MAX_MINIMUM_FREE_MIB {return .Storage_Config}
		minimum = set
	}
	buf: [posix.PATH_MAX + 1]u8
	if len(path) == 0 || len(path) > posix.PATH_MAX {return .Io}
	copy(buf[:], path)
	info: Statvfs
	if statvfs_of(cstring(raw_data(buf[:])), &info) != 0 {return .Io}
	blocks := u64(info.f_bavail)
	if info.f_frsize != 0 && blocks > max(u64) / info.f_frsize {return .Io}
	return .None if blocks * info.f_frsize / (1024 * 1024) >= minimum else .Storage_Low
}

@(private)
Ask :: enum u8 {Failed, Ran, Cancelled, Spent}

// One engine command with an empty environment. Ran only when the client ended
// on its own and its whole output was kept. Cancelled only when the stop was
// seen and nothing is left behind: a stop whose guard could not be reaped is
// Failed, as any lost command. With an allowance the greeting and the command
// get no more than is left of it, and the runner asks it again before every
// request byte and before its guard forks: nothing is launched when it is spent, and an
// answer that arrives at or after its end, or that it cut off, is Spent.
@(private)
ask :: proc(command: Command, guard: string, argv: []string, timeout_ms: u64, out: ^cr.Capture, stop: Stop, a: mem.Allocator, allowance: ^Allowance = nil) -> (code: i32, asked: Ask) {
	if stop_requested(stop) {return 0, .Cancelled}
	limits := cr.Limits{timeout_ms = timeout_ms, grace_ms = cr.DEFAULT_GRACE_MS, hello_ms = cr.DEFAULT_HELLO_MS}
	if allowance != nil {
		left, ok := allowance_left(allowance)
		if !ok {return 0, .Spent}
		limits.timeout_ms, limits.hello_ms = min(limits.timeout_ms, left), min(limits.hello_ms, left)
		limits.budget = {left = allowance_budget, ctx = allowance}
	}
	end, status := command(guard, {argv = argv, cwd = "/"}, limits, stop.stopped, stop.ctx, out, a)
	if status == .Cancelled {return 0, .Cancelled}
	if allowance != nil {
		_, ok := allowance_left(allowance)
		if !ok || status == .Ended && end.kind == .Timed_Out {return 0, .Spent}
	}
	if status != .Ended || end.kind != .Exited || out.total != u64(out.n) || out.n > ANSWER_BYTES {return 0, .Failed}
	return end.code, .Ran
}

@(private)
check_engine :: proc(command: Command, guard: string, e: Engine, stop: Stop, a: mem.Allocator, allowance: ^Allowance) -> Reason {
	client: Client
	if !build_info(&client, e) {return .Engine_Unavailable}
	capture: cr.Capture
	code, asked := ask(command, guard, client.argv[:client.argc], PROBE_MS, &capture, stop, a, allowance)
	if asked == .Cancelled {return .Cancelled}
	if asked != .Ran || code != 0 {return .Engine_Unavailable}
	return .None if parse_info(string(capture.data[:capture.n])) else .Engine_Limits
}

@(private)
image_identity :: proc(command: Command, guard: string, e: Engine, image: string, dst: ^[IMAGE_ID_BYTES]u8, stop: Stop, a: mem.Allocator, allowance: ^Allowance) -> Reason {
	client: Client
	if !build_image(&client, e, image) {return .Image_Missing}
	capture: cr.Capture
	code, asked := ask(command, guard, client.argv[:client.argc], PROBE_MS, &capture, stop, a, allowance)
	if asked == .Cancelled {return .Cancelled}
	// Out of time says nothing about the image.
	if asked == .Spent {return .Engine_Unavailable}
	if asked != .Ran || code != 0 {return .Image_Missing}
	id, ok := parse_image(string(capture.data[:capture.n]))
	if !ok {return .Image_Unsupported}
	copy(dst[:], id)
	return .None
}

// Every check of the engines before a start: each runner's limits once, then
// the identity of each image of a runner once. reason is None only when all
// passed and no stop was seen; at names the probe that was refused.
// command replaces the process runner in a test; nil runs the engine. All the
// probes share allowance, which a caller passes to several lists of one
// admission; nil gives this list one of its own.
// lifetime: allowance is the caller's and is borrowed until this returns.
probe_images :: proc(guard: string, probes: []Probe, stop: Stop, a: mem.Allocator, command: Command = nil, allowance: ^Allowance = nil) -> (at: int, reason: Reason) {
	return probe_with(cr.run if command == nil else command, guard, probes, stop, a, allowance)
}

@(private)
probe_with :: proc(command: Command, guard: string, probes: []Probe, stop: Stop, a: mem.Allocator, allowance: ^Allowance = nil) -> (at: int, reason: Reason) {
	own: Allowance
	shared := allowance if allowance != nil else &own
	for probe, i in probes {
		seen := false
		for earlier in probes[:i] {
			if earlier.engine.runner == probe.engine.runner {seen = true; break}
		}
		if seen {continue}
		if r := check_engine(command, guard, probe.engine, stop, a, shared); r != .None {return i, r}
	}
	for &probe, i in probes {
		source := -1
		for earlier, j in probes[:i] {
			if earlier.engine.runner == probe.engine.runner && earlier.image == probe.image {source = j; break}
		}
		if source >= 0 {
			probe.id = probes[source].id
			continue
		}
		if r := image_identity(command, guard, probe.engine, probe.image, &probe.id, stop, a, shared); r != .None {return i, r}
	}
	// A stop during the last probe admits nothing either.
	if len(probes) > 0 && stop_requested(stop) {return len(probes) - 1, .Cancelled}
	return 0, .None
}

// True when the container of this name is confirmed absent. Neither command
// observes a cancel: a cancelled step must still be cleaned.
// command replaces the process runner in a test; nil runs the engine. ctx is
// handed to both commands and is read by a test's runner only.
// lifetime: ctx is the caller's and is borrowed until this returns; both
// commands are joined by then.
remove :: proc(guard: string, e: Engine, name: string, a: mem.Allocator, command: Command = nil, ctx: rawptr = nil) -> bool {
	return remove_with(cr.run if command == nil else command, guard, e, name, a, ctx)
}

@(private)
remove_with :: proc(command: Command, guard: string, e: Engine, name: string, a: mem.Allocator, ctx: rawptr = nil) -> bool {
	client: Client
	capture: cr.Capture
	// No stopped callback: neither command can be cancelled.
	unstopped := Stop{ctx = ctx}
	if build_remove(&client, e, name) {
		code, asked := ask(command, guard, client.argv[:client.argc], REMOVE_MS, &capture, unstopped, a)
		if asked == .Ran && code == 0 {return true}
	}
	if !build_list(&client, e, name) {return false}
	code, asked := ask(command, guard, client.argv[:client.argc], REMOVE_MS, &capture, unstopped, a)
	if asked != .Ran || code != 0 {return false}
	for b in capture.data[:capture.n] {
		if b != ' ' && b != '\n' && b != '\r' && b != '\t' {return false}
	}
	return true
}

// Starts one container and waits for its client. env carries the step's
// variables to the helper, which hands them to the engine on descriptor 3. The
// removal follows section 7.4.
run :: proc(
	guard: string,
	e: Engine,
	l: Launch,
	env: []cr.Env_Entry,
	stdin: []u8,
	limits: cr.Limits,
	cancelled: cr.Cancel_Check,
	ctx: rawptr,
	out: ^cr.Capture,
	a: mem.Allocator,
) -> (
	outcome: Outcome,
	end: cr.End,
) {
	client: Client
	if !build_run(&client, guard, e, l) {return .Not_Launched, {}}
	request := cr.Request{argv = client.argv[:client.argc], cwd = "/", env = env, stdin = stdin}
	ended, status := cr.run(guard, request, limits, cancelled, ctx, out, a)
	removed := false
	if needs_removal(status, ended) {removed = remove(guard, e, l.name, a)}
	return settle(status, ended, removed), ended
}
