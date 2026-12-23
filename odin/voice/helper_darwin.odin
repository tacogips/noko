package voice

// Helper discovery and verification, direct spawn with an empty environment,
// bounded multiplexed reads and owned teardown. Noko calls no audio API. It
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
GRACE_MS :: 2000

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

// Opens a file that already passed the link and ownership rule, and checks the
// opened file again.
@(private)
open_checked :: proc(path: ^Path, st: ^posix.stat_t) -> (fd: i32, reason: string) {
	if posix.lstat(path_c(path), st) != .OK {return -1, "voice helper digest is unavailable"}
	if !stat_ok(st) {return -1, UNSAFE_HELPER}
	fd = i32(posix.open(path_c(path), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return -1, "voice helper is not readable"}
	if posix.fstat(posix.FD(fd), st) != .OK || !stat_ok(st) {
		_ = c_close(fd)
		return -1, UNSAFE_HELPER
	}
	return fd, ""
}

@(private)
verify_helper :: proc(h: ^Helper) -> string {
	side: Path
	if !path_set(&side, path_string(&h.path), ".sha256") {return "voice helper path is too long"}
	st, side_st: posix.stat_t
	side_fd, side_reason := open_checked(&side, &side_st)
	if side_reason != "" {return side_reason}
	defer c_close(side_fd)
	fd, reason := open_checked(&h.path, &st)
	if reason != "" {return reason}
	defer c_close(fd)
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
	h.id = identity_of(&st)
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
	pid:        c.int,
	out, errs:  c.int,
	own:        Ownership,
	exited:     bool,
	status:     c.int,
	stderr:     [MAX_STDERR_BYTES]u8,
	stderr_len: int,
}

@(private)
spawn_helper :: proc(h: ^Helper, args: []string, p: ^Process) -> string {
	FAILED :: "cannot start the voice helper"
	p^ = {out = -1, errs = -1}
	store := make([dynamic]cstring, context.temp_allocator)
	append(&store, path_c(&h.path))
	for a in args {
		text, err := strings.clone_to_cstring(a, context.temp_allocator)
		if err != nil {return FAILED}
		append(&store, text)
	}
	append(&store, nil)

	// The verified file must still be the one at the path.
	st: posix.stat_t
	if posix.lstat(path_c(&h.path), &st) != .OK || !stat_ok(&st) || identity_of(&st) != h.id {
		return "voice helper changed before launch"
	}

	out, errs: [2]c.int
	if c_pipe(&out) != 0 {return FAILED}
	if c_pipe(&errs) != 0 {
		_ = c_close(out[0])
		_ = c_close(out[1])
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
				ok = c_spawn(&pid, path_c(&h.path), &actions, &attr, raw_data(store), raw_data(envp[:])) == 0
			}
		}
	}
	_ = c_close(out[1])
	_ = c_close(errs[1])
	if !ok {
		_ = c_close(out[0])
		_ = c_close(errs[0])
		return FAILED
	}
	p.pid, p.out, p.errs = pid, out[0], errs[0]
	p.own = Ownership{spawned = true, stdout_open = true, stderr_open = true}
	return ""
}

@(private)
close_stderr :: proc(p: ^Process) {
	if p.own.stderr_open {
		_ = c_close(p.errs)
		p.own.stderr_open = false
		p.errs = -1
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
	Failed,
}

// Blocks for stdout while draining stderr. Cancellation is checked before
// every read.
@(private)
read_stdout :: proc(p: ^Process, buf: []u8) -> (int, Read_Result) {
	for {
		if cancelled() {return 0, .Cancelled}
		out := Pollfd{fd = p.out, events = POLLIN}
		pump_stderr(p, 0)
		ready := c_poll(&out, 1, 20)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Failed
		}
		if ready == 0 || out.revents == 0 {continue}
		if cancelled() {return 0, .Cancelled}
		n := c_read(p.out, raw_data(buf), uint(len(buf)))
		if n > 0 {return n, .Data}
		if n == 0 {return 0, .End}
		if posix.errno() != .EINTR {return 0, .Failed}
	}
}

@(private)
try_reap :: proc(p: ^Process) -> bool {
	if p.exited {return true}
	status: c.int
	if c_waitpid(p.pid, &status, WNOHANG) != p.pid {return false}
	p.status, p.exited = status, true
	p.own.reaped = true
	return true
}

@(private)
wait_exit :: proc(p: ^Process, limit_ms: u64, interruptible: bool) -> bool {
	start := now_ms()
	for {
		if try_reap(p) {return true}
		if interruptible && cancelled() {return false}
		if now_ms() - start >= limit_ms {return false}
		pump_stderr(p, 5)
	}
}

// Releases everything the release plan names. Returns false when the child
// could not be reaped.
@(private)
close_helper :: proc(p: ^Process) -> bool {
	plan := release_plan(p.own)
	if .Close_Stdout in plan {
		_ = c_close(p.out)
		p.own.stdout_open = false
	}
	ok := true
	if .Reap in plan && !try_reap(p) {
		_ = c_kill(-p.pid, SIGTERM)
		if !wait_exit(p, GRACE_MS, false) {
			_ = c_kill(-p.pid, SIGKILL)
			_ = c_kill(p.pid, SIGKILL)
			ok = wait_exit(p, GRACE_MS, false)
		}
	}
	// Collect what is already buffered. A leftover writer cannot hold this up.
	for _ in 0 ..< 64 {
		if !p.own.stderr_open || !pump_stderr(p, 0) {break}
	}
	if .Close_Stderr in plan {close_stderr(p)}
	return ok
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

@(private)
run_devices :: proc(p: ^Process) -> (output: string, reason: string) {
	data := make([dynamic]u8)
	defer delete(data)
	chunk: [4096]u8
	for {
		n, result := read_stdout(p, chunk[:])
		switch result {
		case .Data:
			if len(data) + n > MAX_INVENTORY_BYTES {return "", "voice device list is too large"}
			append(&data, ..chunk[:n])
			continue
		case .Cancelled: return "", "cancelled"
		case .Failed: return "", "cannot read the voice helper"
		case .End:
		}
		break
	}
	if !wait_exit(p, GRACE_MS, true) {return "", cancelled() ? "cancelled" : "voice helper did not exit"}
	if p.status != 0 {return "", "voice helper failed"}
	text, ok := render_inventory(data[:])
	if !ok {return "", "invalid voice device list"}
	return text, ""
}

@(private)
Publisher :: struct {
	box:      Inbox,
	sequence: u64,
	reason:   string,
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
	line := render_line(len(pcm), path_string(&final), peak_db(pcm))
	defer delete(line)
	if !emit_output(line) {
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
		n, result := read_stdout(p, chunk[:])
		switch result {
		case .Data:
		case .Cancelled:
			if !admitted {return "cancelled before capture started"}
			stop = .Cancelled
			break reading
		case .Failed:
			if !admitted {return "cannot read the capture header"}
			stop = .Read_Failed
			break reading
		case .End:
			switch {
			case !admitted: return "missing capture header"
			case !stream_at_boundary(stream): stop = .Partial_End
			case wait_exit(p, GRACE_MS, true): stop = p.status == 0 ? .Clean_End : .Child_Failed
			case: stop = cancelled() ? .Cancelled : .Child_Failed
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
	process := new(Process)
	defer free(process)

	if req.op == .Devices {
		if reason := spawn_helper(&helper, []string{"devices"}, process); reason != "" {
			report_failure(req.op, reason)
			return 1
		}
		output, reason := run_devices(process)
		// Only a successful inventory is allocated, and it is never empty.
		defer if len(output) > 0 {delete(output)}
		if !close_helper(process) && reason == "" {reason = "voice helper shutdown failed"}
		if reason == "" && !emit_output(output) {reason = "writing the result failed"}
		if reason != "" {
			report_failure(req.op, reason)
			report_stderr(process)
			return 1
		}
		return 0
	}

	// All buffers exist before the helper starts.
	stream := new(Stream)
	defer free(stream)
	detector := new(Detector)
	defer free(detector)
	if !stream_init(stream) {
		report_failure(req.op, "out of memory")
		return 1
	}
	defer stream_destroy(stream)
	if !detector_init(detector, req.config) {
		report_failure(req.op, "out of memory")
		return 1
	}
	defer detector_destroy(detector)

	args := make([dynamic]string)
	defer delete(args)
	append(&args, "capture")
	if req.has_device {append(&args, "--device", req.device)}
	append(&args, "--voice-processing", req.voice_processing ? "true" : "false")
	if reason := spawn_helper(&helper, args[:], process); reason != "" {
		report_failure(req.op, reason)
		return 1
	}
	pub := Publisher{box = Inbox{path = req.inbox, retention = retention_of(req.retain_seconds)}}
	reason := run_capture(process, stream, detector, &pub)
	if !close_helper(process) && reason == "" {reason = "voice helper shutdown failed"}
	if reason != "" {
		report_failure(req.op, reason)
		report_stderr(process)
		return 1
	}
	return 0
}
