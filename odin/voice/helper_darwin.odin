package voice

// Helper discovery and verification, direct spawn with an empty environment,
// bounded multiplexed reads and owned teardown of its process group. Noko calls no audio API. It
// never searches PATH and never retries a refused device.

import "base:intrinsics"
import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

HELPER_NAME :: "noko-voice-capture"

@(private)
MAX_SIDECAR_BYTES :: 4096
@(private)
MAX_HELPER_BYTES :: 256 * 1024 * 1024
@(private)
MAX_STDERR_BYTES :: 8192
@(private)
GRACE_MS :: u64(2000)
// One monotonic budget for a whole device inventory: every read, interrupted
// wait, diagnostic and the helper's exit. Capture has none.
@(private)
INVENTORY_BUDGET_MS :: u64(10_000)

// A point on the monotonic clock. The zero value never expires. Tests can
// supply a clock and a local stop request.
@(private)
Deadline :: struct {
	now:     proc(data: rawptr) -> u64,
	stop:    proc(data: rawptr) -> bool,
	data:    rawptr, // lifetime: the frame that made the deadline, which outlives it
	at:      u64,
	limited: bool,
}

@(private)
clock_ms :: proc(d: Deadline) -> u64 {
	return d.now != nil ? d.now(d.data) : now_ms()
}

@(private)
deadline_after :: proc(ms: u64) -> Deadline {
	return Deadline{at = now_ms() + ms, limited = true}
}

@(private)
deadline_expired :: proc(d: Deadline) -> bool {
	return d.limited && clock_ms(d) >= d.at
}

// Set by SIGINT and SIGTERM. Every blocking wait polls it.
@(private)
cancel_flag: i32

@(private)
on_cancel :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&cancel_flag, 1)
}

@(private)
cancelled :: proc() -> bool {
	return intrinsics.atomic_load(&cancel_flag) != 0
}

@(private)
prepare_process :: proc() {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
}

@(private)
emit_output :: proc(text: string) -> bool {
	return write_all(1, transmute([]u8)text)
}

@(private)
emit_error :: proc(text: string) {
	_ = write_all(2, transmute([]u8)text)
}

// Ownership rule of the helper and its digest file.
helper_file_ok :: proc(regular: bool, mode: u16, uid, euid: u32) -> bool {
	return regular && mode & 0o022 == 0 && (uid == 0 || uid == euid)
}

@(private)
Identity :: struct {
	dev, ino, size:          u64,
	mtime_s, mtime_ns:       i64,
	ctime_s, ctime_ns:       i64,
}

@(private)
identity_of :: proc(st: ^posix.stat_t) -> Identity {
	return Identity {
		dev = u64(st.st_dev), ino = u64(st.st_ino), size = u64(st.st_size),
		mtime_s = i64(st.st_mtim.tv_sec), mtime_ns = i64(st.st_mtim.tv_nsec),
		ctime_s = i64(st.st_ctim.tv_sec), ctime_ns = i64(st.st_ctim.tv_nsec),
	}
}

@(private)
Helper :: struct {
	path: Path,
	id:   Identity,
}

@(private)
stat_ok :: proc(st: ^posix.stat_t) -> bool {
	return helper_file_ok(posix.S_ISREG(st.st_mode), transmute(u16)st.st_mode, u32(st.st_uid), u32(posix.geteuid()))
}

@(private)
UNSAFE_HELPER :: "voice helper or digest has unsafe ownership or permissions"

@(private)
Close_Site :: enum u8 { Digest, Binary, Out_Write, Err_Write, Out_Read, Err_Read }

// A close attempt consumes ownership even if the kernel reports an error.
@(private)
close_fd :: proc(fd: ^c.int, site: Close_Site, ops: Child_Ops) -> bool {
	saved := fd^
	fd^ = -1
	closed := c_close(saved) == 0
	injected := ops.after_close != nil && ops.after_close(ops.data, site, saved)
	return closed && !injected
}

// Opens a file that already passed the link and ownership rule, and checks the
// opened file again.
@(private)
open_checked :: proc(path: ^Path, st: ^posix.stat_t, site: Close_Site, ops: Child_Ops) -> (fd: i32, reason: string) {
	if posix.lstat(path_c(path), st) != .OK {return -1, "voice helper digest is unavailable"}
	if !stat_ok(st) {return -1, UNSAFE_HELPER}
	fd = i32(posix.open(path_c(path), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return -1, "voice helper is not readable"}
	if posix.fstat(posix.FD(fd), st) != .OK || !stat_ok(st) {
		_ = close_fd(&fd, site, ops)
		return -1, UNSAFE_HELPER
	}
	return fd, ""
}

@(private)
verify_helper :: proc(h: ^Helper, ops := Child_Ops{}) -> string {
	side: Path
	if !path_set(&side, path_string(&h.path), ".sha256") {return "voice helper path is too long"}
	st, side_st: posix.stat_t
	side_fd, side_reason := open_checked(&side, &side_st, .Digest, ops)
	if side_reason != "" {return side_reason}
	fd, reason := open_checked(&h.path, &st, .Binary, ops)
	candidate: Identity
	if reason == "" {
		candidate = identity_of(&st)
		reason = check_digest(h, side_fd, fd)
		if !close_fd(&fd, .Binary, ops) && reason == "" {reason = "voice helper close failed"}
	}
	if !close_fd(&side_fd, .Digest, ops) && reason == "" {reason = "voice helper close failed"}
	if reason == "" {h.id = candidate}
	return reason
}

@(private)
check_digest :: proc(h: ^Helper, side_fd, fd: c.int) -> string {
	if posix.access(path_c(&h.path), {.X_OK}) != .OK {return "voice helper is not executable"}

	expected: [MAX_SIDECAR_BYTES + 1]u8
	used := 0
	for used < len(expected) {
		n := c_read(side_fd, raw_data(expected[used:]), uint(len(expected) - used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return "voice helper digest is unreadable"}
		if n == 0 {break}
		used += n
	}
	if used > MAX_SIDECAR_BYTES || !utf8.valid_string(string(expected[:used])) {return "voice helper digest mismatch"}

	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [16384]u8
	total := 0
	for {
		n := c_read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return "voice helper is not readable"}
		if n == 0 {break}
		total += n
		if total > MAX_HELPER_BYTES {return "voice helper is too large"}
		sha2.update(&ctx, chunk[:n])
	}
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	actual: [64]u8
	for b, i in digest {
		actual[2 * i], actual[2 * i + 1] = hex[b >> 4], hex[b & 15]
	}
	text := strings.trim_left_space(string(expected[:used]))
	end := strings.index_any(text, " \t\r\n\v\f")
	token := end < 0 ? text : text[:end]
	if token != string(actual[:]) {return "voice helper digest mismatch"}
	return ""
}

// The libexec slot is preferred. The sibling slot is used only when the first
// is absent. An unsafe first candidate is refused.
@(private)
discover_helper :: proc(h: ^Helper) -> string {
	raw: [1024]u8
	size := u32(len(raw))
	image: Path
	if c_exec_path(raw_data(raw[:]), &size) != 0 || !path_resolve(cstring(raw_data(raw[:])), &image) {
		return "cannot locate the noko executable"
	}
	full := path_string(&image)
	slash := strings.last_index_byte(full, '/')
	if slash < 0 {return "cannot locate the noko executable"}
	dir := full[:slash]
	for slot in ([]string{"/../libexec/noko/", "/"}) {
		if !path_set(&h.path, dir, slot, HELPER_NAME) {return "voice helper path is too long"}
		st: posix.stat_t
		if posix.lstat(path_c(&h.path), &st) != .OK {
			e := posix.errno()
			if e == .ENOENT || e == .ENOTDIR {continue}
			return "voice helper cannot be inspected"
		}
		return verify_helper(h)
	}
	return "signed voice capture helper is unavailable"
}

@(private)
Process :: struct {
	pid:          c.int,
	out, errs:    c.int,
	own:          Ownership,
	status:       c.int, // the wait status, valid once own.reaped
	// Latched when the leader turns out not to be our child any more. Its pid
	// and group id may then belong to someone else: nothing is signalled again.
	lost:         bool,
	close_failed: bool,
	ops:          Child_Ops,
	stderr:       [MAX_STDERR_BYTES]u8,
	stderr_len:   int,
}

// Synchronous test probes for child operations, close results and output.
// Every member is nil in production.
@(private)
Child_Ops :: struct {
	data:    rawptr, // lifetime: the test's frame, which outlives the process
	observe: proc(data: rawptr, pid: c.int) -> Leader,
	signal:  proc(data: rawptr, target: c.int, sig: c.int),
	collect: proc(data: rawptr, pid: c.int, status: ^c.int) -> Collected,
	// After each read of stdout. A test may replace what the read observed.
	read:    proc(data: rawptr, n: ^int, failure: ^posix.Errno),
	// Runs after the real close. Returning true injects a close failure.
	after_close: proc(data: rawptr, site: Close_Site, fd: c.int) -> bool,
	emit:        proc(data: rawptr, text: string) -> bool,
}

// The most arguments after the helper path: capture --device <uid>
// --voice-processing <value>.
@(private)
HELPER_ARGS :: 5

// The finished argument vector of one launch, in the caller's own storage, so
// building it cannot fail for want of memory. It points into itself: pass it by
// pointer and never copy it.
@(private)
Argv :: struct {
	slots:  [HELPER_ARGS + 2]cstring, // path, arguments and the nil terminator
	count:  int, // entries before the terminator
	device: [MAX_TOKEN_BYTES + 1]u8,
}

// `path` must stay valid and unchanged until the launch returns.
@(private)
helper_argv :: proc(out: ^Argv, path: cstring, req: Request) -> bool {
	add :: proc(out: ^Argv, value: cstring) {
		out.slots[out.count] = value
		out.count += 1
	}
	out.count = 0
	add(out, path)
	if req.op == .Devices {
		add(out, "devices")
	} else {
		add(out, "capture")
		if req.has_device {
			if len(req.device) > MAX_TOKEN_BYTES || strings.index_byte(req.device, 0) >= 0 {return false}
			copy(out.device[:], req.device)
			out.device[len(req.device)] = 0
			add(out, "--device")
			add(out, cstring(raw_data(out.device[:])))
		}
		add(out, "--voice-processing")
		add(out, req.voice_processing ? "true" : "false")
	}
	out.slots[out.count] = nil
	return true
}

@(private)
spawn_helper :: proc(h: ^Helper, argv: ^Argv, p: ^Process, ops := Child_Ops{}) -> string {
	FAILED :: "cannot start the voice helper"
	p^ = {out = -1, errs = -1, ops = ops}

	// The verified file must still be the one at the path.
	st: posix.stat_t
	if posix.lstat(path_c(&h.path), &st) != .OK || !stat_ok(&st) || identity_of(&st) != h.id {
		return "voice helper changed before launch"
	}

	out, errs: [2]c.int
	if c_pipe(&out) != 0 {return FAILED}
	if c_pipe(&errs) != 0 {
		_ = close_fd(&out[0], .Out_Read, ops)
		_ = close_fd(&out[1], .Out_Write, ops)
		return FAILED
	}
	actions, attr: rawptr
	pid: c.int
	// Closed standard descriptors would collide with the fixed targets.
	ok := out[0] > 2 && out[1] > 2 && errs[0] > 2 && errs[1] > 2 && c_actions_init(&actions) == 0
	if ok {
		defer c_actions_destroy(&actions)
		ok = c_attr_init(&attr) == 0
		if ok {
			defer c_attr_destroy(&attr)
			defaults := u32(1) << uint(SIGPIPE - 1)
			flags := c.short(SPAWN_CLOEXEC_DEFAULT | SPAWN_SETPGROUP | SPAWN_SETSIGDEF)
			ok = c_attr_flags(&attr, flags) == 0 && c_attr_pgroup(&attr, 0) == 0 && c_attr_sigdef(&attr, &defaults) == 0 &&
			     c_actions_open(&actions, 0, "/dev/null", 0, 0) == 0 && c_actions_dup2(&actions, out[1], 1) == 0 &&
			     c_actions_dup2(&actions, errs[1], 2) == 0
			if ok {
				envp := [1]cstring{nil}
				ok = c_spawn(&pid, path_c(&h.path), &actions, &attr, raw_data(argv.slots[:]), raw_data(envp[:])) == 0
				if ok {
					p.pid, p.out, p.errs = pid, out[0], errs[0]
					p.own = Ownership{spawned = true, stdout_open = true, stderr_open = true}
					out[0], errs[0] = -1, -1
				}
			}
		}
	}
	out_closed := close_fd(&out[1], .Out_Write, ops)
	errs_closed := close_fd(&errs[1], .Err_Write, ops)
	if !ok {
		_ = close_fd(&out[0], .Out_Read, ops)
		_ = close_fd(&errs[0], .Err_Read, ops)
		return FAILED
	}
	if !out_closed || !errs_closed {
		p.close_failed = true
		_ = close_helper(p)
		return "voice helper shutdown failed"
	}
	return ""
}

@(private)
close_stderr :: proc(p: ^Process) {
	if p.own.stderr_open {
		p.own.stderr_open = false
		if !close_fd(&p.errs, .Err_Read, p.ops) {p.close_failed = true}
	}
}

// One read of stderr that is known to be ready. Excess bytes are discarded.
@(private)
drain_stderr_once :: proc(p: ^Process) {
	buf: [4096]u8
	n := c_read(p.errs, raw_data(buf[:]), len(buf))
	if n > 0 {
		keep := min(n, MAX_STDERR_BYTES - p.stderr_len)
		copy(p.stderr[p.stderr_len:], buf[:keep])
		p.stderr_len += keep
	} else if n == 0 || posix.errno() != .EINTR {
		close_stderr(p)
	}
}

// The next wait in milliseconds: at most `limit`, and never past the deadline.
@(private)
wait_slice :: proc(d: Deadline, limit: int) -> int {
	if !d.limited {return limit}
	now := clock_ms(d)
	if now >= d.at {return 0}
	return int(min(u64(limit), d.at - now))
}

// Waits up to timeout_ms for stderr data. A closed stderr only sleeps.
@(private)
pump_stderr :: proc(p: ^Process, timeout_ms: int) -> bool {
	pfd := Pollfd{fd = p.own.stderr_open ? p.errs : -1, events = POLLIN}
	if c_poll(&pfd, 1, c.int(timeout_ms)) > 0 && pfd.revents != 0 {
		drain_stderr_once(p)
		return true
	}
	return false
}

@(private)
Read_Result :: enum u8 {
	Data,
	End,
	Cancelled,
	Expired,
	Failed,
}

// Why a bounded wait must stop now, or Data when it may continue.
@(private)
interrupted :: proc(deadline: Deadline) -> Read_Result {
	if cancelled() || (deadline.stop != nil && deadline.stop(deadline.data)) {return .Cancelled}
	if deadline_expired(deadline) {return .Expired}
	return .Data
}

// What wins when a stop request coincides with a finished observation: an end
// of stream, a read error or the leader's exit.
@(private)
Precedence :: enum u8 {
	// A device inventory: a cancelled or expired caller accepts nothing.
	Stop_First,
	// Capture: a failure already observed stays one, since a cancellation
	// would flush and publish what the failed helper delivered.
	Observed_First,
}

// Blocks for stdout while draining stderr. Cancellation and the deadline are
// checked again after every step and before data is accepted, so neither
// progress on a stream nor interruptions extend the deadline. `precedence`
// decides whether they also replace an end of stream or a read error.
@(private)
read_stdout :: proc(p: ^Process, buf: []u8, deadline := Deadline{}, precedence := Precedence.Stop_First) -> (int, Read_Result) {
	for {
		if why := interrupted(deadline); why != .Data {return 0, why}
		out := Pollfd{fd = p.out, events = POLLIN}
		pump_stderr(p, 0)
		if why := interrupted(deadline); why != .Data {return 0, why}
		ready := c_poll(&out, 1, c.int(wait_slice(deadline, 20)))
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Failed
		}
		if ready == 0 || out.revents == 0 {continue}
		if why := interrupted(deadline); why != .Data {return 0, why}
		n := c_read(p.out, raw_data(buf), uint(len(buf)))
		// Taken before the clock is read, which may change it.
		failure := n < 0 ? posix.errno() : posix.Errno.NONE
		if p.ops.read != nil {p.ops.read(p.ops.data, &n, &failure)}
		ended := n == 0 || (n < 0 && failure != .EINTR)
		if !(ended && precedence == .Observed_First) {
			if why := interrupted(deadline); why != .Data {return 0, why}
		}
		if n > 0 {return n, .Data}
		if n == 0 {return 0, .End}
		if failure != .EINTR {return 0, .Failed}
	}
}

@(private)
Leader :: enum u8 {
	Running,
	Exited, // still unreaped, so its pid and group id stay reserved
	Interrupted, // nothing was learned: look again
	Lost, // no longer our child: nothing may be signalled
}

@(private)
Collected :: enum u8 {
	Reaped, // the status is valid
	Pending,
	Interrupted,
	Lost,
}

@(private)
observe_child :: proc(pid: c.int) -> Leader {
	info: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
		return c.int(info.si_pid) == pid ? .Exited : .Running
	}
	return posix.errno() == .EINTR ? .Interrupted : .Lost
}

// Looks at the leader without reaping it. A loss is remembered.
@(private)
leader_state :: proc(p: ^Process) -> Leader {
	if p.lost {return .Lost}
	state := p.ops.observe != nil ? p.ops.observe(p.ops.data, p.pid) : observe_child(p.pid)
	if state == .Lost {p.lost = true}
	return state
}

@(private = "file")
signal_child :: proc(p: ^Process, target: c.int, sig: c.int) {
	if p.lost {return}
	if p.ops.signal != nil {
		p.ops.signal(p.ops.data, target, sig)
	} else {
		_ = c_kill(target, sig)
	}
}

// One attempt to reap. Success is reported only with a wait status.
@(private = "file")
collect_child :: proc(p: ^Process) -> Collected {
	status: c.int
	result: Collected
	if p.ops.collect != nil {
		result = p.ops.collect(p.ops.data, p.pid, &status)
	} else {
		got := c_waitpid(p.pid, &status, WNOHANG)
		switch {
		case got == p.pid: result = .Reaped
		case got == 0: result = .Pending
		case: result = got < 0 && posix.errno() == .EINTR ? .Interrupted : .Lost
		}
	}
	#partial switch result {
	case .Reaped:
		p.status = status
		p.own.reaped = true
	case .Lost: p.lost = true
	}
	return result
}

// How a bounded wait for the leader ended. The zero value is not an exit.
@(private)
Wait :: enum u8 {
	Lost,
	Expired,
	Cancelled,
	Exited, // observed, still unreaped
}

// Waits for the leader to exit. The caller acts on the returned outcome and
// does not sample the clock or the cancellation flag again.
@(private)
wait_exit :: proc(p: ^Process, deadline: Deadline, precedence: Precedence) -> Wait {
	for {
		state := leader_state(p)
		if state == .Lost {return .Lost}
		if precedence == .Observed_First {
			// A cancellation counts only while there is no verdict.
			if state == .Exited {return .Exited}
			if deadline_expired(deadline) {return .Expired}
		}
		#partial switch interrupted(deadline) {
		case .Cancelled: return .Cancelled
		case .Expired: return .Expired
		}
		if state == .Exited {return .Exited}
		pump_stderr(p, wait_slice(deadline, 5))
	}
}

// Collects diagnostics that are already buffered. A leftover writer cannot
// hold this up.
@(private)
drain_ready_stderr :: proc(p: ^Process) {
	for _ in 0 ..< 64 {
		if !p.own.stderr_open || !pump_stderr(p, 0) {break}
	}
}

// Ends the helper's whole process group and reaps the leader once. Until that
// reap the leader holds its pid, which is also the group id, so no signal here
// can reach a reused one. Its windows are its own: an expired or cancelled
// caller still tears down. Returns false when the leader could not be reaped,
// and then signals nothing more if it was lost.
@(private)
end_helper :: proc(p: ^Process) -> bool {
	if !p.own.spawned || p.own.reaped {return true}
	if leader_state(p) == .Lost {return false}
	drain_ready_stderr(p)
	// Draining takes time: the observation that authorizes TERM comes after it.
	state := leader_state(p)
	if state == .Lost {return false}
	// Quiet: the leader has exited and no member holds its diagnostics.
	if !(state == .Exited && !p.own.stderr_open) {
		signal_child(p, -p.pid, SIGTERM)
		grace := deadline_after(GRACE_MS)
		for {
			state = leader_state(p)
			if state == .Lost {return false}
			if (state == .Exited && !p.own.stderr_open) || deadline_expired(grace) {break}
			pump_stderr(p, 5)
		}
	}
	// The last group action. A member that ignores TERM, or outlived the
	// leader, ends here. The second signal covers a leader that left its group.
	if leader_state(p) == .Lost {return false}
	signal_child(p, -p.pid, SIGKILL)
	signal_child(p, p.pid, SIGKILL)
	limit := deadline_after(GRACE_MS)
	for {
		#partial switch collect_child(p) {
		case .Reaped: return true
		case .Lost: return false
		}
		if deadline_expired(limit) {return false}
		pump_stderr(p, 5)
	}
}

// Releases everything the plan names and reports the reap and close verdicts.
@(private)
close_helper :: proc(p: ^Process) -> bool {
	plan := release_plan(p.own)
	if .Close_Stdout in plan {
		p.own.stdout_open = false
		if !close_fd(&p.out, .Out_Read, p.ops) {p.close_failed = true}
	}
	ok := true
	if .Reap in plan {ok = end_helper(p)}
	drain_ready_stderr(p)
	if .Close_Stderr in plan {close_stderr(p)}
	return ok && !p.close_failed
}

// Helper diagnostics with control bytes replaced.
@(private)
report_stderr :: proc(p: ^Process) {
	for &b in p.stderr[:p.stderr_len] {
		if (b < 0x20 && b != '\n' && b != '\t') || b == 0x7f {b = '?'}
	}
	text := strings.trim_space(string(p.stderr[:p.stderr_len]))
	if len(text) > 0 {
		emit_error("voice helper: ")
		emit_error(text)
		emit_error("\n")
	}
}

@(private)
report_failure :: proc(op: Operation, reason: string) {
	buf: [512]u8
	emit_error(fmt.bprintf(buf[:], "voice %s failed: %s\n", operation_name(op), reason))
}

// Retains one chunk whole, or reports that it could not.
@(private)
receive :: proc(data: ^[dynamic]u8, chunk: []u8) -> bool {
	n, err := append(data, ..chunk)
	return err == nil && n == len(chunk)
}

// The whole inventory within one budget, or a reason and no output. The caller
// deletes the output and still closes the helper.
@(private)
run_devices :: proc(p: ^Process, deadline: Deadline) -> (output: string, reason: string) {
	data := make([dynamic]u8)
	defer delete(data)
	chunk: [4096]u8
	for {
		n, result := read_stdout(p, chunk[:], deadline)
		switch result {
		case .Data:
			if len(data) + n > MAX_INVENTORY_BYTES {return "", "voice device list is too large"}
			if !receive(&data, chunk[:n]) {return "", "out of memory"}
			continue
		case .Cancelled: return "", "cancelled"
		case .Expired: return "", "voice device list timed out"
		case .Failed: return "", "cannot read the voice helper"
		case .End:
		}
		break
	}
	switch wait_exit(p, deadline, .Stop_First) {
	case .Exited:
	case .Cancelled: return "", "cancelled"
	case .Expired, .Lost: return "", "voice helper did not exit"
	}
	if !end_helper(p) {return "", "voice helper shutdown failed"}
	if p.status != 0 {return "", "voice helper failed"}
	text, ok := render_inventory(data[:])
	if !ok {return "", "invalid voice device list"}
	// The last look: a list completed too late is released, not returned.
	if why := interrupted(deadline); why != .Data {
		delete(text)
		return "", why == .Cancelled ? "cancelled" : "voice device list timed out"
	}
	return text, ""
}

@(private)
finish_devices :: proc(p: ^Process, deadline: Deadline) -> string {
	output, reason := run_devices(p, deadline)
	// A successful rendering is nonempty and owned through the final write.
	defer if len(output) > 0 {delete(output)}
	clean := close_helper(p)
	if reason != "" {return reason}
	if !clean {return "voice helper shutdown failed"}
	#partial switch interrupted(deadline) {
	case .Cancelled: return "cancelled"
	case .Expired: return "voice device list timed out"
	}
	if !(p.ops.emit != nil ? p.ops.emit(p.ops.data, output) : emit_output(output)) {
		return "writing the result failed"
	}
	return ""
}

@(private)
Publisher :: struct {
	box:      Inbox,
	sequence: u64,
	reason:   string,
	// Takes the announcement instead of standard output. Only tests set it.
	emit:     proc(data: rawptr, line: string) -> bool,
	data:     rawptr, // lifetime: the test's frame, which outlives the publisher
}

@(private)
publish_sink :: proc(user: rawptr, pcm: []i16) -> bool {
	pub := (^Publisher)(user)
	if pub.sequence == max(u64) {
		pub.reason = "segment sequence overflow"
		return false
	}
	pub.sequence += 1
	store: [96]u8
	name := fmt.bprintf(store[:], "voice-%d-%d.wav", epoch_ns(), pub.sequence)
	final: Path
	switch inbox_commit(&pub.box, name, pcm, &final) {
	case .None:
	case .Invalid: pub.reason = "invalid inbox segment"
	case .Unsafe: pub.reason = "inbox is not a private directory without links"
	case .Write_Failed: pub.reason = "inbox write failed"
	case .Collision: pub.reason = "inbox segment already exists"
	case .Published: pub.reason = "inbox failed after publication, committed files may remain"
	}
	if pub.reason != "" {return false}
	// The segment is committed. It is neither removed nor published again.
	line, rendered := render_line_checked(len(pcm), path_string(&final), peak_db(pcm), context.allocator)
	defer if rendered {delete(line)}
	if !rendered || !(pub.emit != nil ? pub.emit(pub.data, line) : emit_output(line)) {
		pub.reason = "writing the result failed after publication, committed files remain"
		return false
	}
	return true
}

// Reads the protocol into the detector. Returns the first failure, or empty.
@(private)
run_capture :: proc(p: ^Process, stream: ^Stream, detector: ^Detector, pub: ^Publisher) -> string {
	chunk: [16384]u8
	samples: [READ_SAMPLES]i16
	admitted := false
	stop: Stop
	reading: for {
		n, result := read_stdout(p, chunk[:], precedence = .Observed_First)
		switch result {
		case .Data:
		case .Cancelled:
			if !admitted {return "cancelled before capture started"}
			stop = .Cancelled
			break reading
		case .Failed, .Expired: // capture sets no deadline
			if !admitted {return "cannot read the capture header"}
			stop = .Read_Failed
			break reading
		case .End:
			switch {
			case !admitted: return "missing capture header"
			case !stream_at_boundary(stream): stop = .Partial_End
			case:
				switch wait_exit(p, deadline_after(GRACE_MS), .Observed_First) {
				case .Exited: stop = end_helper(p) && p.status == 0 ? .Clean_End : .Child_Failed
				case .Cancelled: stop = .Cancelled
				case .Expired, .Lost: stop = .Child_Failed
				}
			}
			break reading
		}
		offset := 0
		for offset < n {
			if admitted && cancelled() {
				stop = .Cancelled
				break reading
			}
			used, event := stream_feed(stream, chunk[offset:n])
			offset += used
			switch event {
			case .More:
			case .Admitted: admitted = true
			case .Bad_Header: return "unsupported voice helper protocol or audio format"
			case .Bad_Length:
				stop = .Corrupt
				break reading
			case .Frame:
				from := 0
				for {
					if cancelled() {
						stop = .Cancelled
						break reading
					}
					count := stream_samples(stream, from, samples[:])
					if count == 0 {break}
					if !detector_push(detector, samples[:count], publish_sink, pub) {return pub.reason != "" ? pub.reason : "detector failed"}
					from += count
				}
			}
		}
	}
	if stop_flushes(stop) {
		if !detector_flush(detector, publish_sink, pub) {return pub.reason != "" ? pub.reason : "detector failed"}
		return ""
	}
	#partial switch stop {
	case .Partial_End: return "truncated voice frame"
	case .Corrupt: return "invalid voice frame length"
	case .Read_Failed: return "cannot read the voice helper"
	}
	return "voice helper failed"
}

@(private)
run_platform :: proc(req: Request) -> int {
	posix.signal(.SIGINT, on_cancel)
	posix.signal(.SIGTERM, on_cancel)
	helper: Helper
	if reason := discover_helper(&helper); reason != "" {
		buf: [512]u8
		emit_error(fmt.bprintf(buf[:], "voice %s is unavailable: %s\n", operation_name(req.op), reason))
		return 1
	}
	return run_helper(&helper, req)
}

// Runs one operation with a verified helper. Every buffer and the argument
// vector exist before the helper starts.
@(private)
run_helper :: proc(helper: ^Helper, req: Request, ops := Child_Ops{}) -> int {
	argv: Argv
	if !helper_argv(&argv, path_c(&helper.path), req) {
		report_failure(req.op, "cannot start the voice helper")
		return 1
	}
	process: Process

	if req.op == .Devices {
		if reason := spawn_helper(helper, &argv, &process, ops); reason != "" {
			report_failure(req.op, reason)
			return 1
		}
		deadline := deadline_after(INVENTORY_BUDGET_MS)
		reason := finish_devices(&process, deadline)
		return helper_status(&process, req.op, reason)
	}

	stream: Stream
	if !stream_init(&stream) {
		report_failure(req.op, "out of memory")
		return 1
	}
	defer stream_destroy(&stream)
	detector: Detector
	if !detector_init(&detector, req.config) {
		report_failure(req.op, "out of memory")
		return 1
	}
	defer detector_destroy(&detector)

	if reason := spawn_helper(helper, &argv, &process, ops); reason != "" {
		report_failure(req.op, reason)
		return 1
	}
	pub := Publisher{
		box = Inbox{path = req.inbox, retention = retention_of(req.retain_seconds)},
		emit = ops.emit,
		data = ops.data,
	}
	reason := run_capture(&process, &stream, &detector, &pub)
	if !close_helper(&process) && reason == "" {reason = "voice helper shutdown failed"}
	return helper_status(&process, req.op, reason)
}

@(private)
helper_status :: proc(p: ^Process, op: Operation, reason: string) -> int {
	if reason == "" {return 0}
	report_failure(op, reason)
	report_stderr(p)
	return 1
}
