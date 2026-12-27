#+build darwin
package main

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
// A parent that exits without stop closes the control socket, which stops the
// child. Bindings given to start are borrowed and must outlive the handle when
// records_owner_open_client is used.
//
// Later workflow CLI wiring, in main.odin before any other branch so the child
// never reads stdin or parses a command.
//
//   if len(args) >= 2 && args[1] == RECORDS_OWNER_MODE {
//       os.exit(records_owner_main(args[2:]))
//   }
//
// Workflow parent.
//
//   path: [1100]u8
//   h: Records_Owner
//   err := records_owner_start(&h, Records_Owner_Config{
//       exe = records_owner_self_path(&path), root = root, principal = principal,
//       bindings = bindings, create = true,
//   })
//   if err != .None { /* h.child_code and h.owner_error say why */ }
//   defer records_owner_stop(&h)
//   c, st := records_owner_open_client(&h, i)   // in process, or
//   fd := records_owner_take(&h, i, true)       // pass to workflow process i
//
// Held identity. owner.open still takes the path, but ro_child binds it to the
// held identity through owner.Config.pin. The owner compares the device and
// inode of the descriptor it actually pinned with the pin before it creates the
// lock, the database or any write, and a mismatch returns .Unsafe with every
// descriptor closed. The checks here before and after the open stay as well.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import records "../../records"
import client "../../records/client"
import service "../../records/client/service"
import owner "../../records/owner"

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
	Resource, // descriptors or memory
	Identity, // the parent directory checks failed
	Spawn, // fork failed
	Handshake, // the child closed or sent a bad READY
	Timeout, // a bounded startup wait ended
	Child_Failed, // the child reported or exited with a failure code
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
}

Records_Owner_Result :: struct {
	code:     int, // exit code, or minus the signal number
	signaled: bool,
	killed:   bool, // the parent had to send SIGKILL
	reaped:   bool, // waitpid returned this child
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
	owner_error: owner.Error,
	result:      Records_Owner_Result,
}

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

ro_put_u8 :: proc(w: ^Ro_Writer, v: u8) {
	w.buf[w.n] = v
	w.n += 1
}

ro_put_u32 :: proc(w: ^Ro_Writer, v: u32) {
	for i in 0 ..< 4 {
		w.buf[w.n + i] = u8(v >> u32(24 - 8 * i))
	}
	w.n += 4
}

ro_put_u64 :: proc(w: ^Ro_Writer, v: u64) {
	for i in 0 ..< 8 {
		w.buf[w.n + i] = u8(v >> u64(56 - 8 * i))
	}
	w.n += 8
}

ro_put_text :: proc(w: ^Ro_Writer, s: string) {
	ro_put_u32(w, u32(len(s)))
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

ro_take :: proc(r: ^Ro_Reader, n: int) -> (data: []u8, ok: bool) {
	if n < 0 || n > len(r.data) - r.pos {
		return nil, false
	}
	data = r.data[r.pos:r.pos + n]
	r.pos += n
	return data, true
}

ro_get_u8 :: proc(r: ^Ro_Reader) -> (v: u8, ok: bool) {
	b := ro_take(r, 1) or_return
	return b[0], true
}

ro_get_u32 :: proc(r: ^Ro_Reader) -> (v: u32, ok: bool) {
	b := ro_take(r, 4) or_return
	for x in b {
		v = v << 8 | u32(x)
	}
	return v, true
}

ro_get_u64 :: proc(r: ^Ro_Reader) -> (v: u64, ok: bool) {
	b := ro_take(r, 8) or_return
	for x in b {
		v = v << 8 | u64(x)
	}
	return v, true
}

// A length checked string that borrows the body. The bound and the bytes left
// are both checked before the slice is made.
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
}

ro_deadline :: proc(ms: int) -> Ro_Deadline {
	return Ro_Deadline{start = time.tick_now(), ms = ms}
}

ro_left :: proc(d: Ro_Deadline) -> int {
	return d.ms - int(time.duration_milliseconds(time.tick_since(d.start)))
}

ro_read_exact :: proc(fd: posix.FD, dst: []u8, d: Ro_Deadline) -> Ro_Wait {
	off := 0
	for off < len(dst) {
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
ro_recv :: proc(fd: posix.FD, kind: u8, max_body: int, d: Ro_Deadline, allocator := context.allocator) -> (body: []u8, st: Ro_Wait) {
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
		return nil, .Failed
	}
	if st = ro_read_exact(fd, buf, d); st != .Ok {
		delete(buf, allocator)
		return nil, st
	}
	return buf, .Ok
}

// ---- directory and lock checks ----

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
	return true
}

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

ro_is_socket :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) == .OK && ro_mode(st) & 0o170000 == 0o140000
}

// ---- child ----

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

@(private)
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

Ro_Watch :: struct {
	fd:   posix.FD,
	stop: ^service.Stop,
	done: u32,
}

// Any byte or the end of the control socket stops the pump. Nothing is parsed.
ro_watch_main :: proc(th: ^thread.Thread) {
	w := (^Ro_Watch)(th.data)
	for intrinsics.atomic_load(&w.done) == 0 {
		pfd := [1]posix.pollfd{{fd = w.fd, events = {.IN}}}
		if posix.poll(raw_data(pfd[:]), 1, 10) <= 0 {
			continue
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
	th := thread.create(ro_watch_main)
	if th == nil {
		return fail(&control, diag, n, .Serve, .None, "thread")
	}
	th.data = &watch
	thread.start(th)
	end_watch :: proc(worker: ^thread.Thread, w: ^Ro_Watch) {
		intrinsics.atomic_store(&w.done, 1)
		thread.join(worker)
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

// ---- parent ----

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
ro_move :: proc(fd: posix.FD) -> posix.FD {
	moved := ro_fcntl(c.int(fd), RO_F_DUPFD_CLOEXEC, c.int(RO_RELOCATE_FD))
	posix.close(fd)
	return posix.FD(moved)
}

// One private pair. The parent end keeps close on exec. The child end is
// relocated and also close on exec until the child dup2 call clears it.
ro_pair :: proc(parent, child: ^posix.FD) -> bool {
	a, b, st := client.pair()
	if st != .None {
		return false
	}
	if !client.set_cloexec(a, true) {
		posix.close(a)
		posix.close(b)
		return false
	}
	moved := ro_move(b)
	if moved < 0 {
		posix.close(a)
		return false
	}
	parent^, child^ = a, moved
	return true
}

ro_decode_exit :: proc(status: c.int) -> Records_Owner_Result {
	low := status & 0x7f
	if low == 0 {
		return Records_Owner_Result{code = int((status >> 8) & 0xff), reaped = true}
	}
	return Records_Owner_Result{code = -int(low), signaled = true, reaped = true}
}

// Wait for the child up to ms. True when it was reaped or is gone.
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
ro_finish :: proc(h: ^Records_Owner, polite: bool) {
	if h.live && polite && h.control.open {
		_ = ro_write_all(h.control.fd, []u8{RO_STOP_BYTE}, ro_deadline(RO_REPLY_MS))
	}
	client.link_close(&h.control)
	for &fd in h.clients {
		if fd >= 0 {
			posix.close(fd)
			fd = -1
		}
	}
	if h.dir >= 0 {
		posix.close(h.dir)
		h.dir = -1
	}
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

	// Hold the directory and pin its identity before anything else.
	root_c: [1100]u8
	copy(root_c[:], cfg.root)
	h.dir = posix.open(cstring(raw_data(root_c[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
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
		for fd in child {
			if fd >= 0 {
				posix.close(fd)
			}
		}
		if null >= 0 {
			posix.close(null)
		}
	}
	pa: posix.FD
	if !ro_pair(&pa, &child[0]) {
		return .Resource
	}
	link, lst := client.link_open(pa)
	if lst != .None {
		return .Resource
	}
	h.control = link
	moved := ro_fcntl(c.int(h.dir), RO_F_DUPFD_CLOEXEC, c.int(RO_RELOCATE_FD))
	if moved < 0 {
		return .Resource
	}
	child[1] = posix.FD(moved)
	for i in 0 ..< n {
		if !ro_pair(&h.clients[i], &child[2 + i]) {
			return .Resource
		}
		h.count = i + 1
	}
	null = posix.open("/dev/null", {.RDWR, .CLOEXEC})
	if null < 0 {
		return .Resource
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

	pid := posix.fork()
	if pid < 0 {
		return .Spawn
	}
	if pid == 0 {
		_ = posix.dup2(null, 0)
		_ = posix.dup2(null, 1)
		if !cfg.diag {
			_ = posix.dup2(null, 2)
		}
		keep: [owner.MAX_CHANNELS + 2]posix.FD
		for i in 0 ..< total {
			target := posix.FD(RO_CONTROL_FD + i)
			if posix.dup2(child[i], target) < 0 {
				posix._exit(126)
			}
			keep[i] = target
		}
		_ = client.close_all_except(keep[:total])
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

	d := ro_deadline(startup_ms)
	if st := ro_send(h.control.fd, RO_KIND_CONFIG, body, d); st != .Ok {
		return ro_start_failure(h, st)
	}
	ready, rst := ro_recv(h.control.fd, RO_KIND_READY, RO_READY_BODY, d, allocator)
	if rst != .Ok || len(ready) != RO_READY_BODY {
		delete(ready, allocator)
		return ro_start_failure(h, rst if rst != .Ok else .Failed)
	}
	defer delete(ready, allocator)
	r := Ro_Reader {
		data = ready,
	}
	code, _ := ro_get_u8(&r)
	oerr, _ := ro_get_u8(&r)
	device, _ := ro_get_u64(&r)
	inode, _ := ro_get_u64(&r)
	if code != 0 {
		h.child_code = int(code)
		if oerr <= u8(owner.Error.Closed) {
			h.owner_error = owner.Error(oerr)
		} else {
			h.owner_error = .Invalid
		}
		_ = ro_settle(h, RO_SETTLE_MS)
		return .Child_Failed
	}
	if u64(h.device) != device || h.inode != inode {
		return .Identity
	}
	return .None
}

// Classify a failed startup read or write. A child that already left tells its
// own exit code, otherwise the wait or the frame is the failure.
ro_start_failure :: proc(h: ^Records_Owner, st: Ro_Wait) -> Records_Owner_Error {
	if st == .Timeout {
		return .Timeout
	}
	if ro_settle(h, RO_SETTLE_MS) && h.result.code != 0 {
		h.child_code = h.result.code
		return .Child_Failed
	}
	return .Handshake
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
	ro_finish(h, true)
	return h.result
}
