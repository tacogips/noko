#+build darwin
package recordsprocess

import "core:c"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import client "../client"
import owner "../owner"

Records_Owner_Exit :: enum u8 {
	Ok        = 0,
	Usage     = 64, // arguments are not exactly the accepted forms
	Fds       = 65, // inherited descriptor layout is not exact
	Control   = 66, // the CONFIG frame is malformed
	Identity  = 67, // directory, root or held identity check failed
	Open      = 68, // the owner did not open, owner.Error says why
	Serve     = 69, // the pump failed
	Handshake = 70, // a bounded startup read or write failed
	Lock      = 71, // the process lock is not held after open
}

Records_Owner_Error :: enum u8 {
	None,
	Invalid, // bad configuration, nothing was started
	Resource, // allocation failed
	Identity, // the parent directory checks failed
	Spawn, // fork failed
	Handshake, // the child closed or sent a bad READY
	Timeout, // a bounded startup wait ended
	Child_Failed, // the child reported or exited with a failure code
	Stopped, // the caller stopped before adopting a data channel
	Descriptor, // a socket, duplicate or other parent descriptor failed
}

Records_Owner_Stop :: struct {
	ctx: rawptr, // lifetime: borrowed only by the synchronous start call
	check: proc(ctx: rawptr) -> bool,
}

Records_Owner_Config :: struct {
	exe:         string, // absolute path of this executable
	root:        string, // canonical private directory, 0700, owned by the caller
	principal:   string,
	bindings:    []client.Binding,
	create:      bool,
	wait_ms:     int, // owner lock wait, zero means the owner default
	diag:        bool, // child words go to the parent stderr
	startup_ms:  int, // zero means RO_STARTUP_MS
	shutdown_ms: int, // zero means RO_SHUTDOWN_MS
	held_dir:    posix.FD,
	borrow_dir:  bool, // duplicate held_dir instead of opening root
	stop:        Records_Owner_Stop,
}

Records_Owner_Result :: struct {
	code:     int, // exit code, or minus the signal number
	signaled: bool,
	killed:   bool, // the parent had to send SIGKILL
	reaped:   bool, // waitpid returned this child
	close_failed: bool,
}

Records_Owner :: struct {
	pid:         posix.pid_t,
	live:        bool,
	control:     client.Link,
	dir:         posix.FD,
	clients:     [owner.MAX_CHANNELS]posix.FD,
	count:       int,
	bindings:    []client.Binding,
	device:      u32,
	inode:       u64,
	shutdown_ms: int,
	child_code:  int, // READY or exit code of a failed child
	ready_failure: bool, // a validated failure READY arrived
	owner_error: owner.Error,
	result:      Records_Owner_Result,
	close_failed: bool,
}

records_owner_self_path :: proc(out: ^[1100]u8) -> string {
	raw: [1100]u8
	size := u32(len(raw) - 1)
	if ro_exe_path(raw_data(raw[:]), &size) != 0 {
		return ""
	}
	if ro_realpath(cstring(raw_data(raw[:])), raw_data(out[:])) == nil {
		return ""
	}
	return string(cstring(raw_data(out[:])))
}

// A regular executable file that nobody but its owner can write.
ro_exe_ok :: proc(exe: string) -> bool {
	buf: [1100]u8
	if !ro_plain_root(exe) || len(exe) + 1 > len(buf) {
		return false
	}
	copy(buf[:], exe)
	st: posix.stat_t
	if posix.stat(cstring(raw_data(buf[:])), &st) != .OK {
		return false
	}
	mode := ro_mode(st)
	return mode & 0o170000 == 0o100000 && mode & 0o111 != 0 && mode & 0o022 == 0
}

// Move a descriptor above the target range, keeping close on exec.
@(private = "file")
ro_move :: proc(fd: posix.FD, close_failed: ^bool) -> posix.FD {
	source := fd
	moved := ro_fcntl(c.int(fd), RO_F_DUPFD_CLOEXEC, c.int(RO_RELOCATE_FD))
	ro_close(&source, close_failed)
	return posix.FD(moved)
}

// One private pair. The parent end keeps close on exec. The child end is
// relocated and also close on exec until the child dup2 call clears it.
@(private = "file")
ro_pair :: proc(parent, child: ^posix.FD, close_failed: ^bool) -> bool {
	a, b, st := client.pair()
	if st != .None {
		return false
	}
	if !client.set_cloexec(a, true) {
		ro_close(&a, close_failed)
		ro_close(&b, close_failed)
		return false
	}
	moved := ro_move(b, close_failed)
	if moved < 0 {
		ro_close(&a, close_failed)
		return false
	}
	parent^, child^ = a, moved
	return true
}

@(private = "file")
ro_decode_exit :: proc(status: c.int) -> Records_Owner_Result {
	low := status & 0x7f
	if low == 0 {
		return Records_Owner_Result{code = int((status >> 8) & 0xff), reaped = true}
	}
	return Records_Owner_Result{code = -int(low), signaled = true, reaped = true}
}

// Wait for the child up to ms. True when it was reaped or is gone.
@(private = "file")
ro_settle :: proc(h: ^Records_Owner, ms: int) -> bool {
	if !h.live {
		return true
	}
	d := ro_deadline(ms)
	for {
		status: c.int
		r := ro_waitpid(c.int(h.pid), &status, RO_WNOHANG)
		if r == c.int(h.pid) {
			h.result = ro_decode_exit(status)
			h.live = false
			return true
		}
		if r < 0 && posix.errno() != .EINTR {
			h.result = Records_Owner_Result {
				code = -1,
			}
			h.live = false
			return true
		}
		if ro_left(d) <= 0 {
			return false
		}
		time.sleep(2 * time.Millisecond)
	}
}

// Release everything and reap the child. A polite end sends the stop byte and
// waits the shutdown bound first. Whatever is left is killed, then waited for.
@(private = "file")
ro_close :: proc(fd: ^posix.FD, failed: ^bool) {
	if fd^ >= 0 {
		if posix.close(fd^) != .OK {failed^ = true}
		fd^ = -1
	}
}

@(private = "file")
ro_finish :: proc(h: ^Records_Owner, polite: bool) {
	if h.live && polite && h.control.open {
		_ = ro_write_all(h.control.fd, []u8{RO_STOP_BYTE}, ro_deadline(RO_REPLY_MS))
	}
	if h.control.open {ro_close(&h.control.fd, &h.close_failed)}
	h.control = {fd = -1}
	for &fd in h.clients {
		ro_close(&fd, &h.close_failed)
	}
	ro_close(&h.dir, &h.close_failed)
	defer {h.result.close_failed = h.close_failed}
	if !h.live {
		return
	}
	if polite && ro_settle(h, h.shutdown_ms) {
		return
	}
	_ = posix.kill(h.pid, .SIGKILL)
	for {
		status: c.int
		r := ro_waitpid(c.int(h.pid), &status, 0)
		if r == c.int(h.pid) {
			h.result = ro_decode_exit(status)
			break
		}
		if r < 0 && posix.errno() == .EINTR {
			continue
		}
		h.result = Records_Owner_Result {
			code = -1,
		}
		break
	}
	h.result.killed = true
	h.live = false
}

// Start the owner child and finish the handshake. On any error the child is
// already killed and reaped and every descriptor is closed.
records_owner_start :: proc(h: ^Records_Owner, cfg: Records_Owner_Config, allocator := context.allocator) -> (err: Records_Owner_Error) {
	h^ = Records_Owner{}
	h.dir = -1
	h.control.fd = -1
	for &fd in h.clients {
		fd = -1
	}
	defer if err != .None {
		ro_finish(h, false)
	}
	n := len(cfg.bindings)
	inline := false
	when ODIN_TEST {
		inline = ro_inline != nil
	}
	if cfg.startup_ms < 0 || cfg.startup_ms > RO_MAX_MS || cfg.shutdown_ms < 0 || cfg.shutdown_ms > RO_MAX_MS || cfg.wait_ms < 0 || cfg.wait_ms > RO_MAX_MS {
		return .Invalid
	}
	if len(cfg.principal) < 1 || len(cfg.principal) > owner.MAX_PRINCIPAL || !utf8.valid_string(cfg.principal) || !ro_bindings_ok(cfg.bindings) {
		return .Invalid
	}
	if !ro_plain_root(cfg.root) || (!inline && !ro_exe_ok(cfg.exe)) {
		return .Invalid
	}
	if ro_config_size(cfg.principal, cfg.root, cfg.bindings) > RO_MAX_CONTROL {
		return .Invalid
	}
	h.bindings = cfg.bindings
	h.shutdown_ms = cfg.shutdown_ms if cfg.shutdown_ms > 0 else RO_SHUTDOWN_MS
	startup_ms := cfg.startup_ms if cfg.startup_ms > 0 else RO_STARTUP_MS
	d := ro_deadline(startup_ms)
	interrupted := false
	d.stop = cfg.stop
	d.stopped = &interrupted
	if st := ro_wait_check(d); st != .Ok {
		return .Stopped if interrupted else .Timeout
	}

	// Hold the directory and pin its identity before anything else.
	root_c: [1100]u8
	copy(root_c[:], cfg.root)
	if cfg.borrow_dir {
		if cfg.held_dir < 0 {return .Identity}
		h.dir = posix.FD(ro_fcntl(c.int(cfg.held_dir), RO_F_DUPFD_CLOEXEC, c.int(3)))
		if h.dir < 0 {return .Descriptor}
	} else {
		h.dir = posix.open(cstring(raw_data(root_c[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if h.dir < 0 {
		return .Identity
	}
	held: posix.stat_t
	if posix.fstat(h.dir, &held) != .OK {
		return .Identity
	}
	h.device, h.inode = u32(held.st_dev), u64(held.st_ino)
	if !ro_verify_directory(h.dir, cfg.root, h.device, h.inode) {
		return .Identity
	}
	body, bok := ro_encode_config(cfg.principal, cfg.root, cfg.bindings, cfg.create, cfg.wait_ms, h.device, h.inode, allocator)
	if !bok {
		delete(body, allocator)
		return .Resource
	}
	defer delete(body, allocator)

	// Child ends and the null descriptor close in the parent on every path.
	total := 2 + n
	child: [owner.MAX_CHANNELS + 2]posix.FD
	for &fd in child {
		fd = -1
	}
	null := posix.FD(-1)
	defer {
		for &fd in child {ro_close(&fd, &h.close_failed)}
		ro_close(&null, &h.close_failed)
	}
	pa: posix.FD
	if !ro_pair(&pa, &child[0], &h.close_failed) {
		return .Descriptor
	}
	link, lst := client.link_open(pa)
	if lst != .None {
		return .Descriptor
	}
	h.control = link
	moved := ro_fcntl(c.int(h.dir), RO_F_DUPFD_CLOEXEC, c.int(RO_RELOCATE_FD))
	if moved < 0 {
		return .Descriptor
	}
	child[1] = posix.FD(moved)
	for i in 0 ..< n {
		if !ro_pair(&h.clients[i], &child[2 + i], &h.close_failed) {
			return .Descriptor
		}
		h.count = i + 1
	}
	null = posix.open("/dev/null", {.RDWR, .CLOEXEC})
	if null >= 0 {null = ro_move(null, &h.close_failed)}
	if null < 0 || h.close_failed {
		return .Descriptor
	}

	// Everything the child needs is built before the fork.
	exe_c: [1100]u8
	copy(exe_c[:], cfg.exe)
	exe := cstring(raw_data(exe_c[:]))
	argv: [4]cstring
	argv[0], argv[1] = exe, RECORDS_OWNER_MODE
	if cfg.diag {
		argv[2] = RECORDS_OWNER_DIAG
	}
	envp := [?]cstring{"PATH=/usr/bin:/bin", "LC_ALL=C", nil}

	limit := min(int(ro_dtable()), RO_MAX_FDS)
	if st := ro_wait_check(d); st != .Ok {
		return .Stopped if interrupted else .Timeout
	}
	pid := posix.fork()
	if pid < 0 {
		return .Spawn
	}
	if pid == 0 {
		if posix.dup2(null, 0) < 0 || posix.dup2(null, 1) < 0 ||
		   (!cfg.diag && posix.dup2(null, 2) < 0) {
			posix._exit(126)
		}
		for i in 0 ..< total {
			if posix.dup2(child[i], posix.FD(RO_CONTROL_FD + i)) < 0 {
				posix._exit(126)
			}
		}
		for fd in RO_CONTROL_FD + total ..< limit {
			posix.close(posix.FD(fd))
		}
		when ODIN_TEST {
			if ro_inline != nil {
				words := [1]string{RECORDS_OWNER_DIAG}
				posix._exit(c.int(ro_inline(words[:] if cfg.diag else words[:0])))
			}
		}
		_ = posix.execve(exe, raw_data(argv[:]), raw_data(envp[:]))
		posix._exit(127)
	}
	h.pid, h.live = pid, true

	for &fd in child {ro_close(&fd, &h.close_failed)}
	ro_close(&null, &h.close_failed)
	if h.close_failed {return .Descriptor}

	if st := ro_send(h.control.fd, RO_KIND_CONFIG, body, d); st != .Ok {
		return ro_start_failure(h, st, d)
	}
	allocation_failed := false
	ready, rst := ro_recv(h.control.fd, RO_KIND_READY, RO_READY_BODY, d, allocator, &allocation_failed)
	if rst != .Ok || len(ready) != RO_READY_BODY {
		delete(ready, allocator)
		if allocation_failed {return .Resource}
		return ro_start_failure(h, rst if rst != .Ok else .Failed, d)
	}
	defer delete(ready, allocator)
	r := Ro_Reader {
		data = ready,
	}
	code, _ := ro_get_u8(&r)
	oerr, _ := ro_get_u8(&r)
	device, _ := ro_get_u64(&r)
	inode, _ := ro_get_u64(&r)
	if st := ro_wait_check(d); st != .Ok {return ro_start_failure(h, st, d)}
	if code != 0 {
		if code < u8(Records_Owner_Exit.Fds) || code > u8(Records_Owner_Exit.Lock) ||
		   oerr > u8(owner.Error.Closed) || device != 0 || inode != 0 ||
		   ((code == u8(Records_Owner_Exit.Open)) != (oerr != 0)) {
			return .Handshake
		}
		h.child_code = int(code)
		h.ready_failure = true
		h.owner_error = owner.Error(oerr)
		if cfg.stop.check == nil { _ = ro_settle(h, min(RO_SETTLE_MS, max(0, ro_left(d)))) }
		return .Child_Failed
	}
	if oerr != 0 {return .Handshake}
	if u64(h.device) != device || h.inode != inode ||
	   !records_owner_directory_matches(h, cfg.root) {
		return .Identity
	}
	return .None
}

// Classify a failed startup read or write. A child that already left tells its
// own exit code, otherwise the wait or the frame is the failure.
@(private = "file")
ro_start_failure :: proc(h: ^Records_Owner, st: Ro_Wait, d: Ro_Deadline) -> Records_Owner_Error {
	if d.stopped^ {return .Stopped}
	if st == .Timeout {return .Timeout}
	wait := 0
	if d.stop.check == nil {wait = min(RO_SETTLE_MS, max(0, ro_left(d)))}
	if ro_settle(h, wait) && h.result.reaped && h.result.code != 0 {
		h.child_code = h.result.code
		return .Child_Failed
	}
	return .Handshake
}

// Revalidate before publishing a client for a directory borrowed from a host.
records_owner_directory_matches :: proc(h: ^Records_Owner, root: string) -> bool {
	return ro_verify_directory(h.dir, root, h.device, h.inode)
}

// True while the child runs. After it leaves, result holds its exit.
records_owner_poll :: proc(h: ^Records_Owner) -> bool {
	if h == nil || !h.live {
		return false
	}
	return !ro_settle(h, 0)
}

// Hand out the parent end of channel i once. With inherit the descriptor
// loses close on exec so one workflow process can receive it. The workflow side
// calls client.open with it and the binding of that channel.
records_owner_take :: proc(h: ^Records_Owner, i: int, inherit: bool) -> posix.FD {
	if h == nil || i < 0 || i >= h.count || h.clients[i] < 0 {
		return -1
	}
	fd := h.clients[i]
	h.clients[i] = -1
	if inherit && !client.set_cloexec(fd, false) {
		posix.close(fd)
		return -1
	}
	return fd
}

// In process client for channel i. client.open owns the descriptor either way.
records_owner_open_client :: proc(h: ^Records_Owner, i: int, timeout_ms := 0, allocator := context.allocator) -> (^client.Client, client.Status) {
	fd := records_owner_take(h, i, false)
	if fd < 0 {
		return nil, .Invalid
	}
	return client.open(fd, h.bindings[i], timeout_ms, allocator)
}

// Stop the child, reap it and close every descriptor still held. Safe to call
// again. The result is the child exit.
records_owner_stop :: proc(h: ^Records_Owner) -> Records_Owner_Result {
	if h == nil {
		return {}
	}
	if h.pid > 0 {ro_finish(h, true)}
	return h.result
}
