#+build darwin
package providertransport

// Private helper mode of the same executable (docs/migration/noko-transport-launch.md).
// A later CLI and the native fixture call host_entry first, before argument
// parsing, configuration, credentials, logging or threads. A private argument
// never reaches ordinary dispatch: it is either the one fixed versioned
// invocation or an unsuccessful exit. There is no helper path, selector,
// environment switch or verdict hook.

import "core:c"
import "core:os"
import "core:sync"

@(private)
entry_ran: u32

// Startup frames between the owner and the helper. Magic, version, kind,
// peer PID, generation and a 16 byte nonce. A challenge alone proves only that
// the sender holds the channel.
@(private)
STARTUP_MAGIC :: u32(0x4e544c31) // "NTL1"
@(private)
STARTUP_BYTES :: 4 + 1 + 1 + 4 + 8 + 16
@(private)
STARTUP_CHALLENGE :: u8(1)
@(private)
STARTUP_ACK :: u8(2)
@(private)
HELPER_STARTUP_NS :: 2 * SECOND_NS // the helper waits this long for the challenge

@(private)
startup_frame :: proc(kind: u8, pid: c.int, gen: u64, nonce: []u8) -> (f: [STARTUP_BYTES]u8) {
	put_u32(f[0:], STARTUP_MAGIC)
	f[4] = TRUST_VERSION
	f[5] = kind
	put_u32(f[6:], u32(pid))
	put_u32(f[10:], u32(gen >> 32))
	put_u32(f[14:], u32(gen))
	copy(f[18:], nonce)
	return f
}

// Parses the common frame fields. The nonce aliases nothing and is copied.
@(private)
startup_parse :: proc(f: []u8, kind: u8) -> (pid: c.int, gen: u64, nonce: [16]u8, ok: bool) {
	if len(f) != STARTUP_BYTES || get_u32(f) != STARTUP_MAGIC || f[4] != TRUST_VERSION || f[5] != kind { return 0, 0, {}, false }
	pid = c.int(get_u32(f[6:]))
	gen = u64(get_u32(f[10:])) << 32 | u64(get_u32(f[14:]))
	copy(nonce[:], f[18:])
	return pid, gen, nonce, gen != 0
}

// Recognizes the private invocation. Returns handled when this process is the
// helper, or an unsuccessful private invocation, and the host must exit with
// code without any other work. Returns not handled for an ordinary host.
@(private)
host_entry_darwin :: proc() -> (handled: bool, code: c.int) {
	sync.atomic_store(&entry_ran, 1)
	args := os.args
	private := false
	for i in 1 ..< len(args) {
		a := args[i]
		if len(a) >= len(HELPER_PREFIX) && a[:len(HELPER_PREFIX)] == HELPER_PREFIX { private = true }
	}
	if !private { return false, 0 }
	if len(args) != 2 || args[1] != HELPER_ARG { return true, 2 }
	return true, helper_main()
}

@(private)
CF_ENCODING_PREFIX :: "__CF_USER_TEXT_ENCODING="

// The owner always spawns with an empty envp. CoreFoundation's initializer then
// adds its one text encoding entry before main, so the helper accepts an empty
// environ or exactly that entry: three "0x" fields of 1 to 16 hex digits joined
// by ':'. The value is only checked for shape, never used, forwarded or logged.
@(private)
helper_env_ok :: proc(env: [^]cstring) -> bool {
	if env == nil || env[0] == nil { return true }
	if env[1] != nil { return false }
	entry := string(env[0])
	if len(entry) < len(CF_ENCODING_PREFIX) || entry[:len(CF_ENCODING_PREFIX)] != CF_ENCODING_PREFIX { return false }
	rest := entry[len(CF_ENCODING_PREFIX):]
	for field in 0 ..< 3 {
		if field > 0 {
			if len(rest) == 0 || rest[0] != ':' { return false }
			rest = rest[1:]
		}
		if len(rest) < 2 || rest[:2] != "0x" { return false }
		rest = rest[2:]
		n := 0
		hex: for n < len(rest) {
			switch rest[n] {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F': n += 1
			case: break hex
			}
		}
		if n < 1 || n > 16 { return false }
		rest = rest[n:]
	}
	return len(rest) == 0
}

// Descriptors 0 to 2 are /dev/null, 3 is the connected stream socket and
// nothing else above it is open. The environment passes helper_env_ok and the
// process has no privilege transition.
@(private)
helper_inventory :: proc() -> bool {
	env := ln_environ()
	if env != nil && !helper_env_ok(env^) { return false }
	if !privilege_plain() { return false }
	for fd in 0 ..< 3 {
		st: Stat
		if ln_fstat(c.int(fd), &st) != 0 || st.mode & S_IFMT != S_IFCHR { return false }
	}
	sock: Stat
	if ln_fstat(HELPER_FD, &sock) != 0 || sock.mode & S_IFMT != S_IFSOCK { return false }
	kind: c.int
	klen: c.uint = size_of(kind)
	if c_getsockopt(HELPER_FD, SOL_SOCKET, SO_TYPE, &kind, &klen) != 0 || kind != SOCK_STREAM { return false }
	for fd in HELPER_FD + 1 ..< HELPER_FD_LIMIT {
		if c_fcntl(c.int(fd), F_GETFD, 0) >= 0 || c_errno_loc()^ != EBADF { return false }
	}
	return true
}

@(private)
helper_xfer :: proc(buf: []u8, send: bool, end_ns: i64) -> bool {
	done := 0
	for done < len(buf) {
		now := tick_ns()
		if now >= end_ns { return false }
		pfd := Pollfd{fd = HELPER_FD, events = POLLOUT if send else POLLIN}
		if c_poll(&pfd, 1, c.int(wait_slice(now, end_ns) / MS_TO_NS) + 1) < 0 {
			if c_errno_loc()^ == EINTR { continue }
			return false
		}
		if pfd.revents == 0 { continue }
		rest := buf[done:] // done < len(buf) holds here, so rest is not empty
		want := uint(len(rest))
		n: int
		if send {
			n = c_send(HELPER_FD, raw_data(rest), want, 0)
		} else {
			n = c_recv(HELPER_FD, raw_data(rest), want, 0)
		}
		if n > 0 {
			done += n
		} else if n == 0 || (c_errno_loc()^ != EINTR && c_errno_loc()^ != EAGAIN) {
			return false
		}
	}
	return true
}

// The helper side of the startup. Exit codes name the first refused check.
@(private)
helper_main :: proc() -> c.int {
	if !helper_inventory() { return 3 }
	_ = ln_signal(SIGPIPE, rawptr(uintptr(1))) // SIG_IGN

	frame: [STARTUP_BYTES]u8
	if !helper_xfer(frame[:], false, tick_ns() + HELPER_STARTUP_NS) { return 4 }
	parent, gen, nonce, ok := startup_parse(frame[:], STARTUP_CHALLENGE)
	if !ok { return 4 }

	// Reciprocal check: our real parent is the sender, runs the same file and
	// has the same validated code identity as this process.
	if parent <= 1 || ln_getppid() != parent { return 5 }
	img: Image
	if !image_open(&img) { return 5 }
	same := image_runs_in(&img, parent)
	image_close(&img)
	if !same { return 5 }

	ack := startup_frame(STARTUP_ACK, ln_getpid(), gen, nonce[:])
	if !helper_xfer(ack[:], true, tick_ns() + HELPER_STARTUP_NS) { return 4 }
	return trust_child_serve(HELPER_FD)
}
