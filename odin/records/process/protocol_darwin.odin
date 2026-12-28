#+build darwin
package recordsprocess

import "base:runtime"
import "core:c"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import records ".."
import client "../client"
import owner "../owner"

// Parent and owner process boundary of the private workflow records.
//
// One child process owns one private principal store. The trusted parent
// holds the store directory, makes one control socket pair and one data socket
// pair per local client, and starts this same executable by absolute path with
// a fixed argument vector and a fixed environment. The child receives only the
// inherited descriptors below. Nothing here opens a listener, reads a workflow
// file or takes SQL, a path, an identity or a grant from authored data.
//
// Inherited layout, fixed.
//   0, 1, 2   null, null, and null or the parent stderr when diagnostics are on
//   3         control socket
//   4         held private directory
//   5 .. 5+n  data socket of channel i, in binding order
// Any other open descriptor makes the child refuse to start.
//
// Startup handshake, bounded by one deadline on each side.
//   1. Parent sends one CONFIG frame on the control socket. It carries the
//      version, the create flag, the lock wait, the identity of the held
//      directory, the principal, the canonical root and one binding per channel.
//   2. Child checks the descriptor layout, the held directory and the root,
//      opens the owner once, then checks that the process lock is held.
//   3. Child adopts all data sockets before sending a success READY frame.
//      READY carries the exit code, owner status and verified directory
//      identity. Parent compares the identity again.
//   4. Child pumps the channels with the real service loop. A stop byte or the
//      close of the control socket ends it, so a vanished parent ends it too.
//
// Exit contract of the child, Records_Owner_Exit. Zero is a clean stop or every
// client closed. Other codes name the first failed stage. Exec failure is 127
// and a failed descriptor setup in the fork is 126. Diagnostics are fixed words
// on stderr and never carry a path, a key, a value or any input byte.
//
// Parent contract. records_owner_start returns Records_Owner_Error and on any
// error has already killed and reaped the child and closed every descriptor.
// records_owner_stop is safe to call again, always reaps, and returns the exit.
RECORDS_OWNER_MODE :: "__records-owner"
RECORDS_OWNER_DIAG :: "--diag"

RO_CONTROL_FD :: 3
RO_DIR_FD :: 4
RO_DATA_FD :: 5
// The parent moves every child end above the target range before the fork, so
// the dup2 calls in the child can never overwrite a source.
RO_RELOCATE_FD :: 80
RO_STARTUP_MS :: 10_000
RO_SHUTDOWN_MS :: 5_000
RO_SETTLE_MS :: 500
RO_REPLY_MS :: 1_000
RO_MAX_MS :: 600_000
RO_MAX_CONTROL :: 2_200_000
RO_MAX_FDS :: 65_536
RO_HEAD :: 8
RO_READY_BODY :: 18
RO_VERSION :: 1
RO_KIND_CONFIG :: 1
RO_KIND_READY :: 2
RO_STOP_BYTE :: u8('S')
RO_F_DUPFD_CLOEXEC :: 67
RO_LOCK_EX_NB :: 6
RO_LOCK_UN :: 8
RO_WNOHANG :: 1


foreign import ro_libc "system:c"

@(default_calling_convention = "c")
foreign ro_libc {
	@(link_name = "realpath")
	ro_realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
	@(link_name = "flock")
	ro_flock :: proc(fd: c.int, operation: c.int) -> c.int ---
	@(link_name = "waitpid")
	ro_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(link_name = "fcntl")
	ro_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
	@(link_name = "getdtablesize")
	ro_dtable :: proc() -> c.int ---
	@(link_name = "_NSGetExecutablePath")
	ro_exe_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
}

ro_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

ro_scope_ok :: proc(s: string) -> bool {
	return records.valid_scope(s) && utf8.valid_string(s)
}

// A root or executable path is absolute and made of plain components.
ro_plain_root :: proc(root: string) -> bool {
	if len(root) < 2 || len(root) > owner.MAX_ROOT || root[0] != '/' || root[len(root) - 1] == '/' {
		return false
	}
	start := 1
	for i := 1; i <= len(root); i += 1 {
		if i < len(root) && root[i] != '/' {
			if root[i] == 0 {
				return false
			}
			continue
		}
		part := root[start:i]
		if len(part) == 0 || part == "." || part == ".." {
			return false
		}
		start = i + 1
	}
	return true
}

// The trusted binding table, checked the same way on both sides.
ro_bindings_ok :: proc(b: []client.Binding) -> bool {
	if len(b) < 1 || len(b) > owner.MAX_CHANNELS || len(b) > client.MAX_LINKS {
		return false
	}
	for x in b {
		if !ro_scope_ok(x.workflow) || len(x.shared) > client.MAX_SHARED {
			return false
		}
		for s in x.shared {
			if !ro_scope_ok(s) {
				return false
			}
		}
	}
	return true
}

// ---- byte coding ----

Ro_Writer :: struct {
	buf: []u8,
	n:   int,
}

Ro_Reader :: struct {
	data: []u8,
	pos:  int,
}

@(private)
ro_put_u8 :: proc(w: ^Ro_Writer, v: u8) {
	w.buf[w.n] = v
	w.n += 1
}

@(private = "file")
ro_put_u32 :: proc(w: ^Ro_Writer, v: u32) {
	for i in 0 ..< 4 {
		w.buf[w.n + i] = u8(v >> u32(24 - 8 * i))
	}
	w.n += 4
}

@(private)
ro_put_u64 :: proc(w: ^Ro_Writer, v: u64) {
	for i in 0 ..< 8 {
		w.buf[w.n + i] = u8(v >> u64(56 - 8 * i))
	}
	w.n += 8
}

@(private = "file")
ro_put_text :: proc(w: ^Ro_Writer, s: string) {
	ro_put_u32(w, u32(len(s)))
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

@(private = "file")
ro_take :: proc(r: ^Ro_Reader, n: int) -> (data: []u8, ok: bool) {
	if n < 0 || n > len(r.data) - r.pos {
		return nil, false
	}
	data = r.data[r.pos:r.pos + n]
	r.pos += n
	return data, true
}

@(private)
ro_get_u8 :: proc(r: ^Ro_Reader) -> (v: u8, ok: bool) {
	b := ro_take(r, 1) or_return
	return b[0], true
}

@(private = "file")
ro_get_u32 :: proc(r: ^Ro_Reader) -> (v: u32, ok: bool) {
	b := ro_take(r, 4) or_return
	for x in b {
		v = v << 8 | u32(x)
	}
	return v, true
}

@(private)
ro_get_u64 :: proc(r: ^Ro_Reader) -> (v: u64, ok: bool) {
	b := ro_take(r, 8) or_return
	for x in b {
		v = v << 8 | u64(x)
	}
	return v, true
}

// A length checked string that borrows the body. The bound and the bytes left
// are both checked before the slice is made.
@(private = "file")
ro_get_text :: proc(r: ^Ro_Reader, max: int) -> (s: string, ok: bool) {
	n := int(ro_get_u32(r) or_return)
	if n > max {
		return "", false
	}
	b := ro_take(r, n) or_return
	if !utf8.valid_string(string(b)) {
		return "", false
	}
	return string(b), true
}

ro_config_size :: proc(principal, root: string, b: []client.Binding) -> int {
	n := 1 + 1 + 4 + 4 + 8 + 4 + len(principal) + 4 + len(root) + 4
	for x in b {
		n += 4 + len(x.workflow) + 1 + 4
		for s in x.shared {
			n += 4 + len(s)
		}
	}
	return n
}

// One CONFIG body. The caller has checked the inputs.
ro_encode_config :: proc(
	principal, root: string,
	b: []client.Binding,
	create: bool,
	wait_ms: int,
	device: u32,
	inode: u64,
	allocator := context.allocator,
) -> (
	body: []u8,
	ok: bool,
) {
	size := ro_config_size(principal, root, b)
	buf, err := make([]u8, size, allocator)
	if err != nil {
		return nil, false
	}
	w := Ro_Writer {
		buf = buf,
	}
	ro_put_u8(&w, RO_VERSION)
	ro_put_u8(&w, 1 if create else 0)
	ro_put_u32(&w, u32(wait_ms))
	ro_put_u32(&w, device)
	ro_put_u64(&w, inode)
	ro_put_text(&w, principal)
	ro_put_text(&w, root)
	ro_put_u32(&w, u32(len(b)))
	for x in b {
		ro_put_text(&w, x.workflow)
		ro_put_u8(&w, transmute(u8)x.allowed)
		ro_put_u32(&w, u32(len(x.shared)))
		for s in x.shared {
			ro_put_text(&w, s)
		}
	}
	return buf, w.n == size
}

// The decoded trusted launch state. Strings borrow the body.
Ro_Config :: struct {
	create:    bool,
	wait_ms:   int,
	device:    u32,
	inode:     u64,
	principal: string,
	root:      string,
	bindings:  []client.Binding,
}

ro_destroy_config :: proc(cfg: ^Ro_Config, allocator := context.allocator) {
	for b in cfg.bindings {
		delete(b.shared, allocator)
	}
	delete(cfg.bindings, allocator)
	cfg^ = {}
}

// Strict decode. Unknown versions or flags, bad lengths, bad UTF-8, counts out
// of range, truncation and trailing bytes are all refused.
ro_decode_config :: proc(body: []u8, allocator := context.allocator) -> (cfg: Ro_Config, ok: bool) {
	cfg, ok = ro_decode_config_raw(body, allocator)
	if !ok {
		ro_destroy_config(&cfg, allocator)
	}
	return cfg, ok
}

@(private = "file")
ro_decode_config_raw :: proc(body: []u8, allocator: runtime.Allocator) -> (cfg: Ro_Config, ok: bool) {
	r := Ro_Reader {
		data = body,
	}
	version := ro_get_u8(&r) or_return
	flags := ro_get_u8(&r) or_return
	if version != RO_VERSION || flags & ~u8(1) != 0 {
		return cfg, false
	}
	wait := ro_get_u32(&r) or_return
	if wait > RO_MAX_MS {
		return cfg, false
	}
	cfg.create = flags == 1
	cfg.wait_ms = int(wait)
	cfg.device = ro_get_u32(&r) or_return
	cfg.inode = ro_get_u64(&r) or_return
	cfg.principal = ro_get_text(&r, owner.MAX_PRINCIPAL) or_return
	cfg.root = ro_get_text(&r, owner.MAX_ROOT) or_return
	if len(cfg.principal) < 1 || !ro_plain_root(cfg.root) {
		return cfg, false
	}
	count := int(ro_get_u32(&r) or_return)
	if count < 1 || count > owner.MAX_CHANNELS {
		return cfg, false
	}
	table, terr := make([]client.Binding, count, allocator)
	if terr != nil {
		return cfg, false
	}
	cfg.bindings = table
	for i in 0 ..< count {
		table[i].workflow = ro_get_text(&r, records.MAX_SCOPE) or_return
		perms := ro_get_u8(&r) or_return
		if perms >= 1 << 6 {
			return cfg, false
		}
		table[i].allowed = transmute(client.Permissions)perms
		shared := int(ro_get_u32(&r) or_return)
		if shared > client.MAX_SHARED {
			return cfg, false
		}
		if shared > 0 {
			list, lerr := make([]string, shared, allocator)
			if lerr != nil {
				return cfg, false
			}
			table[i].shared = list
			for j in 0 ..< shared {
				list[j] = ro_get_text(&r, records.MAX_SCOPE) or_return
			}
		}
	}
	if r.pos != len(body) || !ro_bindings_ok(table) {
		return cfg, false
	}
	return cfg, true
}

// ---- bounded socket io ----

Ro_Wait :: enum u8 {
	Ok,
	Timeout,
	Closed,
	Failed,
}

Ro_Deadline :: struct {
	start: time.Tick,
	ms:    int,
	stop: Records_Owner_Stop,
	stopped: ^bool, // lifetime: the synchronous parent handshake
}

ro_deadline :: proc(ms: int) -> Ro_Deadline {
	return Ro_Deadline{start = time.tick_now(), ms = ms}
}

ro_left :: proc(d: Ro_Deadline) -> int {
	return d.ms - int(time.duration_milliseconds(time.tick_since(d.start)))
}

@(private)
ro_wait_check :: proc(d: Ro_Deadline) -> Ro_Wait {
	if d.stop.check != nil && d.stop.check(d.stop.ctx) {
		d.stopped^ = true
		return .Failed
	}
	return .Timeout if ro_left(d) <= 0 else .Ok
}

ro_read_exact :: proc(fd: posix.FD, dst: []u8, d: Ro_Deadline) -> Ro_Wait {
	off := 0
	for off < len(dst) {
		if st := ro_wait_check(d); st != .Ok {return st}
		n := posix.read(fd, raw_data(dst[off:]), c.size_t(len(dst)) - c.size_t(off))
		if n > 0 {
			off += int(n)
			continue
		}
		if n == 0 {
			return .Closed
		}
		e := posix.errno()
		if e == .EINTR {
			continue
		}
		if e != .EAGAIN {
			return .Failed
		}
		left := ro_left(d)
		if left <= 0 {
			return .Timeout
		}
		pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		if posix.poll(raw_data(pfd[:]), 1, c.int(min(left, 10))) < 0 && posix.errno() != .EINTR {
			return .Failed
		}
	}
	return .Ok
}

ro_write_all :: proc(fd: posix.FD, src: []u8, d: Ro_Deadline) -> Ro_Wait {
	off := 0
	for off < len(src) {
		if st := ro_wait_check(d); st != .Ok {return st}
		n := posix.write(fd, raw_data(src[off:]), c.size_t(len(src)) - c.size_t(off))
		if n > 0 {
			off += int(n)
			continue
		}
		e := posix.errno()
		if n == 0 || (e != .EINTR && e != .EAGAIN) {
			return .Failed
		}
		if e == .EINTR {
			continue
		}
		left := ro_left(d)
		if left <= 0 {
			return .Timeout
		}
		pfd := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
		if posix.poll(raw_data(pfd[:]), 1, c.int(min(left, 10))) < 0 && posix.errno() != .EINTR {
			return .Failed
		}
	}
	return .Ok
}

@(private)
ro_send :: proc(fd: posix.FD, kind: u8, body: []u8, d: Ro_Deadline) -> Ro_Wait {
	if len(body) > RO_MAX_CONTROL {
		return .Failed
	}
	head: [RO_HEAD]u8
	w := Ro_Writer {
		buf = head[:],
	}
	ro_put_u8(&w, u8('R'))
	ro_put_u8(&w, u8('O'))
	ro_put_u8(&w, RO_VERSION)
	ro_put_u8(&w, kind)
	ro_put_u32(&w, u32(len(body)))
	if st := ro_write_all(fd, head[:], d); st != .Ok {
		return st
	}
	return ro_write_all(fd, body, d)
}

// The length is checked against the bound before anything is allocated.
@(private)
ro_recv :: proc(fd: posix.FD, kind: u8, max_body: int, d: Ro_Deadline, allocator := context.allocator, allocation_failed: ^bool = nil) -> (body: []u8, st: Ro_Wait) {
	head: [RO_HEAD]u8
	if st = ro_read_exact(fd, head[:], d); st != .Ok {
		return nil, st
	}
	if head[0] != u8('R') || head[1] != u8('O') || head[2] != RO_VERSION || head[3] != kind {
		return nil, .Failed
	}
	r := Ro_Reader {
		data = head[4:],
	}
	n := int(ro_get_u32(&r) or_else u32(max(u32)))
	if n > max_body {
		return nil, .Failed
	}
	if n == 0 {
		return nil, .Ok
	}
	buf, err := make([]u8, n, allocator)
	if err != nil {
		if allocation_failed != nil {allocation_failed^ = true}
		return nil, .Failed
	}
	if st = ro_read_exact(fd, buf, d); st != .Ok {
		delete(buf, allocator)
		return nil, st
	}
	return buf, .Ok
}

// ---- directory and lock checks ----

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
