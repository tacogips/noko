#+build darwin
package recordsprocess

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:sys/posix"
import "core:thread"
import "core:time"
import client "../client"
import service "../client/service"
import owner "../owner"

// The held descriptor is the private directory with the identity the parent
// pinned, and the canonical root still names that same directory.
ro_verify_directory :: proc(fd: posix.FD, root: string, device: u32, inode: u64) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return false
	}
	if ro_mode(st) != 0o040700 || u32(st.st_uid) != u32(posix.geteuid()) {
		return false
	}
	if u32(st.st_dev) != device || u64(st.st_ino) != inode {
		return false
	}
	if !ro_plain_root(root) {
		return false
	}
	named: [1100]u8
	if len(root) + 1 > len(named) {
		return false
	}
	copy(named[:], root)
	path := cstring(raw_data(named[:]))
	resolved: [1100]u8
	if ro_realpath(path, raw_data(resolved[:])) == nil || string(cstring(raw_data(resolved[:]))) != root {
		return false
	}
	by_name: posix.stat_t
	if posix.stat(path, &by_name) != .OK {
		return false
	}
	return u32(by_name.st_dev) == device && u64(by_name.st_ino) == inode
}

// The fixed lock file of the held directory is locked by someone else, which
// after a successful open can only be the owner of this process. A lock that
// can be taken here was not held.
@(private = "file")
ro_lock_held :: proc(dir: posix.FD) -> bool {
	fd := posix.openat(dir, owner.LOCK_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || ro_mode(st) != 0o100600 || st.st_nlink != 1 || u32(st.st_uid) != u32(posix.geteuid()) {
		return false
	}
	if ro_flock(c.int(fd), RO_LOCK_EX_NB) == 0 {
		_ = ro_flock(c.int(fd), RO_LOCK_UN)
		return false
	}
	return posix.errno() == .EAGAIN
}

@(private = "file")
ro_fd_open :: proc(fd: int) -> bool {
	return posix.fcntl(posix.FD(fd), .GETFD) >= 0
}

// Descriptors 3 up to the last data socket are open and nothing else is.
ro_layout_ok :: proc(n, limit: int, is_open: proc(fd: int) -> bool) -> bool {
	if n < 1 || n > owner.MAX_CHANNELS {
		return false
	}
	last := RO_DATA_FD + n
	if limit < last {
		return false
	}
	for fd in 3 ..< limit {
		if is_open(fd) != (fd < last) {
			return false
		}
	}
	return true
}

@(private = "file")
ro_is_socket :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && ro_mode(st) & 0o170000 == 0o140000
}

// ---- child ----

@(private = "file")
ro_say :: proc(diag: bool, word: string) {
	if !diag {
		return
	}
	prefix := "noko: records owner: "
	_ = posix.write(2, raw_data(transmute([]u8)prefix), c.size_t(len(prefix)))
	_ = posix.write(2, raw_data(transmute([]u8)word), c.size_t(len(word)))
	nl := u8('\n')
	_ = posix.write(2, &nl, 1)
}

// A failure or success word for the parent. Best effort and bounded.
@(private = "file")
ro_reply :: proc(fd: posix.FD, code: Records_Owner_Exit, oerr: owner.Error, device: u32, inode: u64) -> bool {
	body: [RO_READY_BODY]u8
	w := Ro_Writer {
		buf = body[:],
	}
	ro_put_u8(&w, u8(code))
	ro_put_u8(&w, u8(oerr))
	ro_put_u64(&w, u64(device))
	ro_put_u64(&w, inode)
	return ro_send(fd, RO_KIND_READY, body[:], ro_deadline(RO_REPLY_MS)) == .Ok
}

@(private = "file")
Ro_Ready :: struct {
	fd:        posix.FD,
	device:    u32,
	inode:     u64,
	stop:      ^service.Stop,
	attempted: bool,
	sent:      bool,
}

@(private)
ro_publish_ready :: proc(data: rawptr) -> bool {
	ready := cast(^Ro_Ready)data
	ready.attempted = true
	ready.sent = ro_reply(ready.fd, .Ok, .None, ready.device, ready.inode)
	when ODIN_TEST {
		if ready.sent && ro_test_wait_for_stop && !ro_test_await_stop(ready.stop) {
			return false
		}
	}
	return ready.sent
}

@(private = "file")
Ro_Watch :: struct {
	fd:   posix.FD,
	stop: ^service.Stop,
	done: u32,
}

// Any byte or the end of the control socket stops the pump. Nothing is parsed.
@(private = "file")
ro_watch_main :: proc(w: ^Ro_Watch) {
	for intrinsics.atomic_load(&w.done) == 0 {
		pfd := [1]posix.pollfd{{fd = w.fd, events = {.IN}}}
		count := posix.poll(raw_data(pfd[:]), 1, 10)
		if count == 0 || (count < 0 && posix.errno() == .EINTR) {
			continue
		}
		if count < 0 {
			service.request_stop(w.stop)
			return
		}
		b: u8
		n := posix.read(w.fd, &b, 1)
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {
			continue
		}
		service.request_stop(w.stop)
		return
	}
}

@(private = "file")
ro_close_data :: proc(n: int) {
	for i in 0 ..< n {
		posix.close(posix.FD(RO_DATA_FD + i))
	}
}

// The owner entry. args are the tail after RECORDS_OWNER_MODE. Only no argument
// or exactly RECORDS_OWNER_DIAG is accepted.
records_owner_main :: proc(args: []string) -> int {
	diag := false
	switch {
	case len(args) == 0:
	case len(args) == 1 && args[0] == RECORDS_OWNER_DIAG:
		diag = true
	case:
		return int(Records_Owner_Exit.Usage)
	}
	return int(ro_child(diag))
}

@(private = "file")
ro_child :: proc(diag: bool) -> Records_Owner_Exit {
	control, lst := client.link_open(posix.FD(RO_CONTROL_FD))
	if lst != .None {
		ro_say(diag, "control")
		return .Fds
	}
	defer client.link_close(&control)
	body, rst := ro_recv(control.fd, RO_KIND_CONFIG, RO_MAX_CONTROL, ro_deadline(RO_STARTUP_MS))
	if rst != .Ok {
		ro_say(diag, "handshake")
		return .Handshake
	}
	defer delete(body)
	cfg, cok := ro_decode_config(body)
	if !cok {
		ro_say(diag, "config")
		_ = ro_reply(control.fd, .Control, .None, 0, 0)
		return .Control
	}
	defer ro_destroy_config(&cfg)
	n := len(cfg.bindings)
	fail :: proc(link: ^client.Link, verbose: bool, channels: int, code: Records_Owner_Exit, why: owner.Error, word: string) -> Records_Owner_Exit {
		ro_say(verbose, word)
		_ = ro_reply(link.fd, code, why, 0, 0)
		ro_close_data(channels)
		return code
	}
	if !ro_layout_ok(n, min(int(ro_dtable()), RO_MAX_FDS), ro_fd_open) {
		return fail(&control, diag, n, .Fds, .None, "descriptors")
	}
	for i in 0 ..< n {
		if !ro_is_socket(posix.FD(RO_DATA_FD + i)) {
			return fail(&control, diag, n, .Fds, .None, "descriptors")
		}
	}
	defer posix.close(posix.FD(RO_DIR_FD))
	if !ro_verify_directory(posix.FD(RO_DIR_FD), cfg.root, cfg.device, cfg.inode) {
		return fail(&control, diag, n, .Identity, .None, "identity")
	}
	channels, chok := service.owner_channels(cfg.bindings)
	if !chok {
		return fail(&control, diag, n, .Open, .Resource, "resource")
	}
	defer delete(channels)
	pin := owner.Pin {
		set    = true,
		device = i32(cfg.device),
		inode  = cfg.inode,
	}
	o, oerr := owner.open(cfg.root, cfg.principal, channels, owner.Config{create = cfg.create, wait_ms = cfg.wait_ms, pin = pin})
	if oerr != .None {
		return fail(&control, diag, n, .Open, oerr, "open")
	}
	defer owner.close(o)
	// Identity again after the open, then the lock the open must hold.
	if !ro_verify_directory(posix.FD(RO_DIR_FD), cfg.root, cfg.device, cfg.inode) {
		return fail(&control, diag, n, .Identity, .None, "identity")
	}
	if !ro_lock_held(posix.FD(RO_DIR_FD)) {
		return fail(&control, diag, n, .Lock, .None, "lock")
	}
	stop: service.Stop
	watch := Ro_Watch {
		fd   = control.fd,
		stop = &stop,
	}
	// lifetime: ro_child owns watch and stop until end_watch joins the worker.
	th := thread.create_and_start_with_poly_data(&watch, ro_watch_main)
	if th == nil {
		return fail(&control, diag, n, .Serve, .None, "thread")
	}
	end_watch :: proc(worker: ^thread.Thread, w: ^Ro_Watch) {
		intrinsics.atomic_store(&w.done, 1)
		thread.destroy(worker)
	}
	endpoints: [owner.MAX_CHANNELS]posix.FD
	for i in 0 ..< n {
		endpoints[i] = posix.FD(RO_DATA_FD + i)
	}
	// lifetime: serve borrows ready only for its synchronous callback.
	ready := Ro_Ready{fd = control.fd, device = cfg.device, inode = cfg.inode, stop = &stop}
	exit := service.serve(o, endpoints[:n], service.Config{
		stop = &stop,
		ready = ro_publish_ready,
		ready_data = &ready,
	})
	end_watch(th, &watch)
	if !ready.attempted {
		ro_say(diag, "serve")
		_ = ro_reply(control.fd, .Serve, .None, 0, 0)
		return .Serve
	}
	if !ready.sent {
		ro_say(diag, "ready")
		return .Handshake
	}
	if exit == .Stopped || exit == .Drained {
		return .Ok
	}
	ro_say(diag, "serve")
	return .Serve
}


when ODIN_TEST {
	// Set by tests to run the child in a forked copy without exec.
	ro_inline: proc(args: []string) -> int
	ro_test_wait_for_stop: bool

	// Force the parent to close the peers and signal stop before the pump proceeds.
	ro_test_await_stop :: proc(stop: ^service.Stop) -> bool {
		d := ro_deadline(3000)
		for intrinsics.atomic_load(&stop.flag) == 0 {
			if ro_left(d) <= 0 {
				return false
			}
			time.sleep(time.Millisecond)
		}
		return true
	}

}

when #config(RUNHOST_DRIVER, false) || ODIN_TEST {
	// The driver and Odin test binaries have no CLI dispatcher. They accept only
	// the exact self-exec arguments, through the same child layout checks.
	@(init, private)
	ro_fixture_entry :: proc "contextless"() {
		args, ok := runtime.args__.([]cstring)
		if !ok || len(args) < 2 || string(args[1]) != RECORDS_OWNER_MODE {return}
		context = runtime.default_context()
		switch {
		case len(args) == 2:
			posix._exit(cast(i32)records_owner_main(nil))
		case len(args) == 3 && string(args[2]) == RECORDS_OWNER_DIAG:
			diag := [1]string{RECORDS_OWNER_DIAG}
			posix._exit(cast(i32)records_owner_main(diag[:]))
		}
	}
}
