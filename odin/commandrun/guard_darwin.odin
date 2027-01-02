package commandrun

// The guard: noko itself, started as the leader of a private process group. It
// starts the program inside that group and kills the group when noko closes its
// pipe, by any death including SIGKILL. Single threaded.

import "core:c"
import "core:mem"
import "core:sys/posix"

foreign import libc "system:c"

GUARD_VERB       :: "__command-guard"
// Grace between the polite stop and the group kill.
DEFAULT_GRACE_MS :: 2000

@(private)
SIGHUP :: 1
@(private)
SIGINT :: 2
@(private)
SIGQUIT :: 3
@(private)
SIGKILL :: 9
@(private)
SIGPIPE :: 13
@(private)
SIGTERM :: 15
@(private)
SIG_DFL :: uintptr(0)
@(private)
SIG_IGN :: uintptr(1)
@(private)
Handler :: #type proc "c" (sig: c.int)
@(private)
SIG_SETMASK :: 3
@(private)
EINTR :: 4
@(private)
EPIPE :: 32
@(private)
EAGAIN :: 35
@(private)
F_SETFD :: 2
@(private)
F_GETFL :: 3
@(private)
F_SETFL :: 4
@(private)
O_WRONLY :: 0x0001
@(private)
O_NONBLOCK :: 0x0004
@(private)
WNOHANG :: 0x0001
@(private)
POLLIN :: 0x0001
@(private)
POLLOUT :: 0x0004
@(private)
CHECK_SLICE_MS :: 20
@(private)
DRAIN_LIMIT :: 1 << 20
// Interrupted reads of the output in a row before the capture counts as lost.
@(private)
EINTR_LIMIT :: 16

@(private)
Poll_Fd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "getpid")
	g_getpid :: proc() -> c.int ---
	@(private, link_name = "getpgrp")
	g_getpgrp :: proc() -> c.int ---
	@(private, link_name = "signal")
	g_signal :: proc(sig: c.int, handler: Handler) -> Handler ---
	@(private, link_name = "sigprocmask")
	g_sigprocmask :: proc(how: c.int, set, old: ^u32) -> c.int ---
	@(private, link_name = "fork")
	g_fork :: proc() -> c.int ---
	@(private, link_name = "execve")
	g_execve :: proc(path: cstring, argv, envp: [^]cstring) -> c.int ---
	@(private, link_name = "_exit")
	g_exit :: proc(code: c.int) -> ! ---
	@(private, link_name = "pipe")
	g_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(private, link_name = "dup2")
	g_dup2 :: proc(fd, newfd: c.int) -> c.int ---
	@(private, link_name = "close")
	g_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "open")
	g_open :: proc(path: cstring, flags: c.int, #c_vararg args: ..any) -> c.int ---
	@(private, link_name = "fcntl")
	g_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
	@(private, link_name = "chdir")
	g_chdir :: proc(path: cstring) -> c.int ---
	@(private, link_name = "fchdir")
	g_fchdir :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	g_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	g_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "poll")
	g_poll :: proc(fds: [^]Poll_Fd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	g_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private, link_name = "kill")
	g_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private, link_name = "__error")
	g_errno :: proc() -> ^c.int ---
	@(private, link_name = "clock_gettime_nsec_np")
	g_clock :: proc(clock_id: c.int) -> u64 ---
	@(private, link_name = "_NSGetExecutablePath")
	g_exe_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
	@(private, link_name = "realpath")
	g_realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
}

// The resolved path of the running program, "" when it cannot be named.
self_path :: proc(buf: ^[1100]u8) -> string {
	raw: [1100]u8
	size := u32(len(raw) - 1)
	if g_exe_path(raw_data(raw[:]), &size) != 0 {return ""}
	if g_realpath(cstring(raw_data(raw[:])), raw_data(buf[:])) == nil {return ""}
	return string(cstring(raw_data(buf[:])))
}

@(private)
now_ms :: proc "contextless" () -> u64 {
	return g_clock(4) / 1_000_000
}

// The guard signals only a group it leads.
@(private)
signal_own_group :: proc "contextless" (sig: c.int) {
	me := g_getpid()
	if me > 1 && g_getpgrp() == me {
		g_kill(-me, sig)
	}
}

@(private)
write_all :: proc "contextless" (fd: c.int, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := g_write(fd, raw_data(data[done:]), uint(left))
		if n > 0 {
			done += n
			continue
		}
		if n < 0 && g_errno()^ == EINTR {continue}
		return false
	}
	return true
}

@(private)
read_exact :: proc "contextless" (fd: c.int, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := g_read(fd, raw_data(data[done:]), uint(left))
		if n > 0 {
			done += n
			continue
		}
		if n < 0 && g_errno()^ == EINTR {continue}
		return false
	}
	return true
}

@(private)
send_frame :: proc "contextless" (tag: u8, payload: []u8) -> bool {
	head: [FRAME_HEAD]u8
	frame_head(&head, tag, len(payload))
	return write_all(1, head[:]) && write_all(1, payload)
}

@(private)
Child_Fds :: struct {
	stdin, stdout, status, null: c.int,
}

@(private)
Status_Note :: struct #packed {
	stage: u8,
	error: i32,
}

// Between fork and execve: async-signal-safe calls only, no allocation.
@(private)
exec_child :: proc "contextless" (fds: Child_Fds, cwd: cstring, cwd_fd: c.int, argv, envp: [^]cstring) -> ! {
	for sig in ([?]c.int{SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM}) {
		g_signal(sig, transmute(Handler)SIG_DFL)
	}
	none: u32 = 0
	g_sigprocmask(SIG_SETMASK, &none, nil)
	note := Status_Note{stage = u8(Spawn_Stage.Exec)}
	if g_dup2(fds.stdin, 0) >= 0 && g_dup2(fds.stdout, 1) >= 0 && g_dup2(fds.null, 2) >= 0 {
		changed := g_fchdir(cwd_fd) if cwd_fd >= 0 else g_chdir(cwd)
		if changed != 0 {
			note.stage = u8(Spawn_Stage.Chdir)
		} else {
			g_execve(argv[0], argv, envp)
		}
	}
	note.error = i32(g_errno()^)
	_ = g_write(fds.status, &note, size_of(note))
	g_exit(127)
}

// The calls a test may replace. A nil Guard.calls uses the system ones, and so
// does a nil read, send or now. read reports a failure in errno, like read(2).
@(private)
Guard_Calls :: struct {
	ctx:   rawptr,
	fcntl: proc(ctx: rawptr, fd, cmd, arg: c.int) -> c.int,
	fork:  proc(ctx: rawptr) -> c.int,
	read:  proc(ctx: rawptr, fd: c.int, buf: []u8) -> int,
	send:  proc(ctx: rawptr, data: []u8) -> bool,
	now:   proc(ctx: rawptr) -> u64,
}

@(private)
guard_fcntl :: proc(g: ^Guard, fd, cmd, arg: c.int) -> c.int {
	if g.calls != nil {return g.calls.fcntl(g.calls.ctx, fd, cmd, arg)}
	return g_fcntl(fd, cmd, arg)
}

// Both ends close on exec. On failure the ends that were made stay in `ends`
// for the caller to close, and errno names the failing call.
@(private)
open_pipe :: proc(g: ^Guard, ends: ^[2]c.int) -> bool {
	if g_pipe(ends) != 0 {
		ends^ = {-1, -1}
		return false
	}
	return guard_fcntl(g, ends[0], F_SETFD, 1) != -1 && guard_fcntl(g, ends[1], F_SETFD, 1) != -1
}

@(private)
nonblocking :: proc(g: ^Guard, fd: c.int) -> bool {
	flags := guard_fcntl(g, fd, F_GETFL, 0)
	return flags >= 0 && guard_fcntl(g, fd, F_SETFL, flags | O_NONBLOCK) != -1
}

@(private)
Guard :: struct {
	phase:                Guard_Phase,
	pid:                  c.int,
	child_in, child_out:  c.int,
	status_rd:            c.int,
	written:              int,
	note:                 Status_Note,
	failed_start:         bool,
	stop_since:           u64,
	end:                  End,
	// A probe's deadline in now_ms time, zero for an ordinary request, and when
	// the request was read.
	deadline, received:   u64,
	// lifetime: borrowed from a test for the length of spawn; nil in the guard.
	calls:                ^Guard_Calls,
}

@(private)
close_fd :: proc "contextless" (fd: ^c.int) {
	if fd^ >= 0 {
		g_close(fd^)
		fd^ = -1
	}
}

// Applies one action. false means the guard is finished.
@(private)
act :: proc(g: ^Guard, event: Guard_Event) -> bool {
	next, action := guard_step(g.phase, event)
	g.phase = next
	switch action {
	case .None, .Spawn:
		return true
	case .Term_Group:
		g.stop_since = now_ms()
		signal_own_group(SIGTERM)
		return true
	case .Kill_Group:
		signal_own_group(SIGKILL)
		return false
	case .Report:
		payload: [END_SIZE]u8
		encode_end(&payload, g.end)
		_ = send_frame('X', payload[:])
		// Descendants end with the command.
		signal_own_group(SIGKILL)
		return false
	case .Exit:
		return false
	}
	return false
}

// Every descriptor is prepared before the fork, so a failure starts nothing and
// leaves nothing open. The child ends stay blocking.
@(private)
spawn :: proc(g: ^Guard, cwd: cstring, argv, envp: [^]cstring, has_input: bool, pin := Directory_Pin{}, absolute_cwd := "") -> bool {
	Fds :: struct {
		stdin, stdout, status: [2]c.int,
		null:                  c.int,
	}
	release_fds :: proc(fds: ^Fds) {
		for pair in ([?]^[2]c.int{&fds.stdin, &fds.stdout, &fds.status}) {
			close_fd(&pair[0])
			close_fd(&pair[1])
		}
		close_fd(&fds.null)
	}
	// errno is read before any close can change it.
	fail :: proc(g: ^Guard, fds: ^Fds, stage: Spawn_Stage) -> bool {
		g.end = {kind = .Spawn_Failed, stage = stage, code = i32(g_errno()^)}
		release_fds(fds)
		return false
	}
	fds := Fds{stdin = {-1, -1}, stdout = {-1, -1}, status = {-1, -1}, null = -1}
	if !open_pipe(g, &fds.stdin) || !open_pipe(g, &fds.stdout) || !open_pipe(g, &fds.status) {
		return fail(g, &fds, .Pipe)
	}
	fds.null = g_open("/dev/null", c.int(O_WRONLY))
	if fds.null < 0 || guard_fcntl(g, fds.null, F_SETFD, 1) == -1 {return fail(g, &fds, .Pipe)}
	// The parent ends: a full or empty pipe must never stop supervise.
	if !nonblocking(g, fds.stdin[1]) || !nonblocking(g, fds.stdout[0]) || !nonblocking(g, fds.status[0]) {
		return fail(g, &fds, .Pipe)
	}
	// The last thing before the fork: a request may have waited in the pipe.
	if g.deadline != 0 {
		now := g.calls.now(g.calls.ctx) if g.calls != nil && g.calls.now != nil else now_ms()
		if now == 0 || g.received == 0 || now < g.received || now >= g.deadline {
			release_fds(&fds)
			g.end = {kind = .Timed_Out}
			return false
		}
	}
	cwd_fd: c.int = -1
	if pin.root != "" {
		cwd_fd = c.int(open_pinned_cwd(pin,absolute_cwd))
		if cwd_fd < 0 {
			release_fds(&fds)
			g.end = PIN_REFUSED
			return false
		}
	}
	defer close_fd(&cwd_fd)
	pid := g.calls.fork(g.calls.ctx) if g.calls != nil else g_fork()
	if pid < 0 {return fail(g, &fds, .Fork)}
	if pid == 0 {
		exec_child({stdin = fds.stdin[0], stdout = fds.stdout[1], status = fds.status[1], null = fds.null}, cwd, cwd_fd, argv, envp)
	}
	g.pid = pid
	g.child_in, g.child_out, g.status_rd = fds.stdin[1], fds.stdout[0], fds.status[0]
	g_close(fds.stdin[0])
	g_close(fds.stdout[1])
	g_close(fds.status[1])
	g_close(fds.null)
	if !has_input {close_fd(&g.child_in)}
	return true
}

@(private)
drain_status :: proc "contextless" (g: ^Guard) {
	if g.status_rd < 0 {return}
	note: Status_Note
	n := g_read(g.status_rd, &note, size_of(note))
	if n == size_of(note) {
		g.note, g.failed_start = note, true
	}
	if n == size_of(note) || n == 0 {close_fd(&g.status_rd)}
}

// What one read of the program's output found. Lost: bytes may be missing, so
// the run has no trustworthy result.
@(private)
Output_Read :: enum u8 {Moved, Empty, Closed, Lost, Owner_Gone}

// One read of the program's output, forwarded as one frame. Empty means the
// pipe would block and Closed that it ended. An interrupted read is tried again
// at most EINTR_LIMIT times; that and any other failure lose the capture.
@(private)
forward_output :: proc(g: ^Guard) -> (moved: int, found: Output_Read) {
	if g.child_out < 0 {return 0, .Closed}
	buf: [FRAME_MAX]u8
	for _ in 0 ..= EINTR_LIMIT {
		n: int
		if g.calls != nil && g.calls.read != nil {
			n = g.calls.read(g.calls.ctx, g.child_out, buf[:])
		} else {
			n = g_read(g.child_out, &buf[0], len(buf))
		}
		if n > 0 {
			sent: bool
			if g.calls != nil && g.calls.send != nil {
				sent = g.calls.send(g.calls.ctx, buf[:n])
			} else {
				sent = send_frame('O', buf[:n])
			}
			return n, .Moved if sent else .Owner_Gone
		}
		if n == 0 {
			close_fd(&g.child_out)
			return 0, .Closed
		}
		error := g_errno()^
		if error == EAGAIN {return 0, .Empty}
		if error != EINTR {break}
	}
	close_fd(&g.child_out)
	return 0, .Lost
}

// Forwards what the ended program left in the pipe, up to DRAIN_LIMIT bytes.
// false: the capture or the owner is lost and no end may be reported.
@(private)
drain_output :: proc(g: ^Guard) -> bool {
	drained := 0
	for drained < DRAIN_LIMIT {
		moved, found := forward_output(g)
		#partial switch found {
		case .Lost, .Owner_Gone: return false
		case .Empty, .Closed: return true
		}
		drained += moved
	}
	return true
}

// Every decision comes from guard_step.
@(private)
supervise :: proc(g: ^Guard, stdin: []u8) {
	head: [FRAME_HEAD]u8
	head_n := 0
	for {
		fds: [4]Poll_Fd
		n := 0
		fds[n] = {fd = 0, events = POLLIN}
		n += 1
		out_at, status_at, in_at := -1, -1, -1
		if g.child_out >= 0 {
			fds[n] = {fd = g.child_out, events = POLLIN}
			out_at = n
			n += 1
		}
		if g.status_rd >= 0 {
			fds[n] = {fd = g.status_rd, events = POLLIN}
			status_at = n
			n += 1
		}
		if g.child_in >= 0 {
			fds[n] = {fd = g.child_in, events = POLLOUT}
			in_at = n
			n += 1
		}
		if g_poll(raw_data(fds[:]), c.uint(n), CHECK_SLICE_MS) < 0 && g_errno()^ != EINTR {
			_ = act(g, .Owner_Gone)
			return
		}
		if fds[0].revents != 0 {
			got := g_read(0, &head[head_n], uint(FRAME_HEAD - head_n))
			if got == 0 || got < 0 && g_errno()^ != EINTR && g_errno()^ != EAGAIN {
				_ = act(g, .Owner_Gone)
				return
			}
			if got > 0 {head_n += got}
			if head_n == FRAME_HEAD {
				head_n = 0
				// Anything but the empty stop frame is a broken owner.
				stop := head[0] == 'T' && head[1] == 0 && head[2] == 0 && head[3] == 0 && head[4] == 0
				if !act(g, .Stop if stop else .Owner_Gone) {return}
			}
		}
		if status_at >= 0 && fds[status_at].revents != 0 {drain_status(g)}
		if in_at >= 0 && fds[in_at].revents != 0 {
			if g.written < len(stdin) {
				left := len(stdin) - g.written
				w := g_write(g.child_in, raw_data(stdin[g.written:]), uint(left))
				if w > 0 {g.written += w}
				// A program that closed its stdin is not an error.
				if w < 0 && g_errno()^ != EAGAIN && g_errno()^ != EINTR {g.written = len(stdin)}
			}
			if g.written >= len(stdin) {close_fd(&g.child_in)}
		}
		// A lost capture ends like a lost owner: the group dies and no end frame
		// is sent, so the attempt is Lost.
		if out_at >= 0 && fds[out_at].revents != 0 {
			if _, found := forward_output(g); found == .Lost || found == .Owner_Gone {
				_ = act(g, .Owner_Gone)
				return
			}
		}
		status: c.int
		if g_waitpid(g.pid, &status, WNOHANG) == g.pid {
			drain_status(g)
			if !drain_output(g) {
				_ = act(g, .Owner_Gone)
				return
			}
			signal := status & 0x7f
			if g.failed_start {
				g.end = {kind = .Spawn_Failed, stage = Spawn_Stage(g.note.stage), code = g.note.error}
				_ = act(g, .Spawn_Failed)
			} else {
				g.end = {kind = .Exited, code = i32((status >> 8) & 0xff)} if signal == 0 else {kind = .Signalled, code = i32(signal)}
				_ = act(g, .Child_Ended)
			}
			return
		}
		if g.phase == .Stopping && now_ms() - g.stop_since >= DEFAULT_GRACE_MS {
			_ = act(g, .Grace_Over)
			return
		}
	}
}

@(private)
cstring_of :: proc(s: string, a: mem.Allocator) -> (cstring, bool) {
	buf, err := make([]u8, len(s) + 1, a)
	if err != nil {return nil, false}
	copy(buf, s)
	return cstring(raw_data(buf)), true
}

@(private)
read_request :: proc(a: mem.Allocator) -> (r: Request, deadline: u64, event: Guard_Event) {
	head: [FRAME_HEAD]u8
	if !read_exact(0, head[:]) {return {}, 0, .Owner_Gone}
	size := int(load_u32(head[1:]))
	if head[0] == 'T' && size == 0 {return {}, 0, .Stop}
	probe := head[0] == 'P'
	extra := PROBE_HEAD if probe else 0
	if head[0] != 'R' && head[0] != 'C' && !probe || size <= extra || size > MAX_REQUEST + extra {return {}, 0, .Request_Bad}
	body, err := make([]u8, size, a)
	if err != nil {return {}, 0, .Request_Bad}
	if !read_exact(0, body) {return {}, 0, .Owner_Gone}
	request: Request
	ok: bool
	if probe {
		request, deadline, ok = decode_probe(body, a)
	} else if head[0] == 'C' {
		request, ok = decode_pinned(body,a)
	} else {
		request, ok = decode_request(body, a)
	}
	if !ok {return {}, 0, .Request_Bad}
	return request, deadline, .Request_Ok
}

// The whole guard process. Its memory ends with it.
guard_main :: proc() -> int {
	if g_getpgrp() != g_getpid() {return 2}
	for sig in ([?]c.int{SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM}) {
		g_signal(sig, transmute(Handler)SIG_IGN)
	}
	hello := HELLO
	if !send_frame('H', transmute([]u8)hello) {return 1}
	a := context.allocator
	request, deadline, event := read_request(a)
	g := Guard{child_in = -1, child_out = -1, status_rd = -1, deadline = deadline, received = now_ms()}
	next, action := guard_step(g.phase, event)
	g.phase = next
	if action != .Spawn {return 0}
	argv, aerr := make([]cstring, len(request.argv) + 1, a)
	envp, eerr := make([]cstring, len(request.env) + 1, a)
	if aerr != nil || eerr != nil {return 1}
	for arg, i in request.argv {
		text, ok := cstring_of(arg, a)
		if !ok {return 1}
		argv[i] = text
	}
	for entry, i in request.env {
		buf, err := make([]u8, len(entry.name) + len(entry.value) + 2, a)
		if err != nil {return 1}
		copy(buf, entry.name)
		buf[len(entry.name)] = '='
		copy(buf[len(entry.name) + 1:], entry.value)
		envp[i] = cstring(raw_data(buf))
	}
	cwd, ok := cstring_of(request.cwd, a)
	if !ok {return 1}
	if !spawn(&g, cwd, raw_data(argv), raw_data(envp), len(request.stdin) > 0, request.pin, request.cwd) {
		_ = act(&g, .Spawn_Failed)
		return 0
	}
	supervise(&g, request.stdin)
	return 0
}

@(private)
pinned_identity :: proc(info: posix.stat_t) -> Directory_Identity {
	return {u64(u32(info.st_dev)),u64(info.st_ino)}
}

@(private)
guard_exact_path :: proc(fd: posix.FD, path: string) -> bool {
	buf: [MAX_ARG+1]u8
	if posix.fcntl(fd,transmute(posix.FCNTL_Cmd)i32(50),&buf[0]) < 0 {return false}
	return string(cstring(&buf[0])) == path
}

@(private)
guard_pinned_paths :: proc(root_fd, cwd_fd: posix.FD, root, cwd: string) -> bool {
	return cwd_fd > 2 && guard_exact_path(cwd_fd,cwd) &&
		(root_fd == cwd_fd || guard_exact_path(root_fd,root))
}

// Independent of the coordinator's snapshot descriptors. The child inherits
// only the checked cwd until exec closes it.
@(private)
open_pinned_cwd :: proc(pin: Directory_Pin, cwd: string) -> posix.FD {
	cur := posix.open("/",{.DIRECTORY,.NOFOLLOW,.CLOEXEC,.NONBLOCK})
	if cur < 0 {return -1}
	keep := false
	root_fd: posix.FD = -1
	defer {
		if root_fd >= 0 && root_fd != cur {_ = posix.close(root_fd)}
		if !keep {_ = posix.close(cur)}
	}
	start := 1
	for start < len(cwd) {
		end := start
		for end < len(cwd) && cwd[end] != '/' {end += 1}
		part := cwd[start:end]
		if len(part) == 0 || len(part) > MAX_PATH || part == "." || part == ".." {return -1}
		name: [MAX_PATH+1]u8
		copy(name[:],part)
		next := posix.openat(cur,cstring(&name[0]),{.DIRECTORY,.NOFOLLOW,.CLOEXEC,.NONBLOCK})
		if next < 0 {return -1}
		info,named: posix.stat_t
		valid := posix.fstat(next,&info) == .OK &&
			posix.fstatat(cur,cstring(&name[0]),&named,{.SYMLINK_NOFOLLOW}) == .OK &&
			pinned_identity(info) == pinned_identity(named) &&
			guard_exact_path(next,cwd[:end])
		closed := cur == root_fd || posix.close(cur) == .OK
		cur = next
		if !valid || !closed {return -1}
		id := pinned_identity(info)
		if end == len(pin.root) {
			if id != pin.root_identity || u32(transmute(posix._mode_t)info.st_mode) != 0o040700 ||
				info.st_uid != posix.geteuid() {return -1}
			root_fd = cur
		}
		if root_fd >= 0 && id.device != pin.root_identity.device {return -1}
		if end == len(cwd) && id != pin.cwd_identity {return -1}
		if end+1 == len(cwd) {return -1}
		start = end+1
	}
	if root_fd < 0 || !guard_pinned_paths(root_fd,cur,pin.root,cwd) {return -1}
	if root_fd != cur {
		closed := posix.close(root_fd) == .OK
		root_fd = -1
		if !closed {return -1}
	}
	keep = true
	return cur
}
