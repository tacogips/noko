package workerhost

import "base:runtime"
import "core:c"
import "core:crypto/sha2"
import "core:sys/posix"
import placement "../placement"

// Darwin system layer of the offline worker host. libc is declared directly as
// flowrun and aicli do. Every descriptor is closed by its owner. No function here
// uses the shell, the network or a user supplied executable.

foreign import libc "system:System"

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(private)
Rlimit :: struct {
	cur: u64,
	max: u64,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, n: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "pipe")
	c_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(private, link_name = "dup2")
	c_dup2 :: proc(from, to: c.int) -> c.int ---
	@(private, link_name = "dup")
	c_dup :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "fsync")
	c_fsync :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "fchmod")
	c_fchmod :: proc(fd: c.int, mode: u16) -> c.int ---
	@(private, link_name = "getenv")
	c_getenv :: proc(name: cstring) -> cstring ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: c.int, op: c.int) -> c.int ---
	@(private, link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
	@(private, link_name = "getpid")
	c_getpid :: proc() -> c.int ---
	@(private, link_name = "getppid")
	c_getppid :: proc() -> c.int ---
	@(private, link_name = "setrlimit")
	c_setrlimit :: proc(resource: c.int, lim: ^Rlimit) -> c.int ---
	@(private, link_name = "getrlimit")
	c_getrlimit :: proc(resource: c.int, lim: ^Rlimit) -> c.int ---
	@(private, link_name = "umask")
	c_umask :: proc(mask: u16) -> u16 ---
	@(private, link_name = "mkdirat")
	c_mkdirat :: proc(fd: c.int, path: cstring, mode: u16) -> c.int ---
	@(private, link_name = "unlinkat")
	c_unlinkat :: proc(fd: c.int, path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "renameatx_np")
	c_renameatx :: proc(from_fd: c.int, from: cstring, to_fd: c.int, to: cstring, flags: c.uint) -> c.int ---
	@(private, link_name = "clock_gettime_nsec_np")
	c_clock_nsec :: proc(clock_id: c.int) -> u64 ---
	@(private, link_name = "arc4random_buf")
	c_random :: proc(buf: rawptr, n: uint) ---
	@(private, link_name = "_NSGetExecutablePath")
	c_exec_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
	@(private, link_name = "realpath")
	c_realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
	@(private, link_name = "_NSGetEnviron")
	c_environ :: proc() -> ^[^]cstring ---
	@(private, link_name = "usleep")
	c_usleep :: proc(us: c.uint) -> c.int ---
	@(private, link_name = "__error")
	c_errno :: proc() -> ^c.int ---
	@(private, link_name = "posix_spawn")
	c_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	c_actions_init :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	c_actions_destroy :: proc(actions: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	c_actions_dup2 :: proc(actions: ^rawptr, from, to: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	c_actions_open :: proc(actions: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addfchdir_np")
	c_actions_fchdir :: proc(actions: ^rawptr, fd: c.int) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	c_attr_init :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	c_attr_destroy :: proc(attr: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	c_attr_flags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
}

@(private)
CLOCK_MONOTONIC :: 6 // continuous, keeps counting through sleep
@(private)
SPAWN_CLOEXEC_DEFAULT :: 0x4000
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
POLLIN :: 0x1
@(private)
RLIMIT_CPU :: 0
@(private)
RLIMIT_FSIZE :: 1
@(private)
RLIMIT_CORE :: 4
@(private)
RLIMIT_NOFILE :: 8
@(private)
SIGKILL :: 9
@(private)
SIGTERM :: 15
@(private)
SIGPIPE :: 13
@(private)
EINTR :: 4
@(private)
WNOHANG :: 1
@(private)
AT_REMOVEDIR :: 0x80
@(private)
RENAME_EXCL :: 4

now_ms :: proc() -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC) / 1_000_000
}

random_bytes :: proc(out: []u8) {
	c_random(raw_data(out), uint(len(out)))
}

// The running image, pinned by file identity and SHA-256.
Image :: struct {
	path:     [1024]u8,
	path_len: int,
	dev, ino: u64,
	sha:      placement.Digest,
}

image_cpath :: proc(img: ^Image) -> cstring {
	return cstring(raw_data(img.path[:]))
}

pin_image :: proc() -> (img: Image, ok: bool) {
	tmp: [1024]u8
	size := u32(len(tmp))
	if c_exec_path(raw_data(tmp[:]), &size) != 0 {return {}, false}
	if c_realpath(cstring(raw_data(tmp[:])), raw_data(img.path[:])) == nil {return {}, false}
	for img.path_len < len(img.path) && img.path[img.path_len] != 0 {img.path_len += 1}
	if img.path_len == 0 || img.path_len >= len(img.path) {return {}, false}
	fd := i32(posix.open(image_cpath(&img), {.CLOEXEC}, {}))
	if fd < 0 {return {}, false}
	defer c_close(fd)
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISREG(st.st_mode) {return {}, false}
	img.dev = u64(st.st_dev)
	img.ino = u64(st.st_ino)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [65536]u8
	for {
		n := c_read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 {return {}, false}
		if n == 0 {break}
		sha2.update(&ctx, chunk[:n])
	}
	sha2.final(&ctx, img.sha[:])
	return img, true
}

// Descriptor and directory helpers. Every walk is relative to a pinned descriptor.

@(private)
private_dir :: proc(st: posix.stat_t) -> bool {
	mode := transmute(u16)st.st_mode
	return posix.S_ISDIR(st.st_mode) && st.st_uid == posix.geteuid() && mode & 0o7777 == 0o700
}

@(private)
private_file :: proc(st: posix.stat_t) -> bool {
	mode := transmute(u16)st.st_mode
	return posix.S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == posix.geteuid() && mode & 0o7777 == 0o600
}

// A directory below parent. Never follows a link and requires owner-only access.
open_private_dir :: proc(parent: i32, name: cstring, create: bool) -> i32 {
	if create {_ = c_mkdirat(parent, name, 0o700)}
	fd := i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return -1}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !private_dir(st) {
		_ = c_close(fd)
		return -1
	}
	return fd
}

// The root directory from an absolute path without symbolic links. Ancestors must
// not be writable by others. The last component must be a private directory.
open_root :: proc(path: string) -> i32 {
	if len(path) < 2 || len(path) > 1000 || path[0] != '/' {return -1}
	fd := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return -1}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {
				_ = c_close(fd)
				return -1
			}
			continue
		}
		part := path[start:i]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
			_ = c_close(fd)
			return -1
		}
		name: [256]u8
		copy(name[:], part)
		next := i32(posix.openat(posix.FD(fd), cstring(raw_data(name[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		_ = c_close(fd)
		if next < 0 {return -1}
		fd = next
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) != .OK {
			_ = c_close(fd)
			return -1
		}
		mode := transmute(u16)st.st_mode
		last := i == len(path)
		ok := posix.S_ISDIR(st.st_mode) && ((st.st_uid == posix.geteuid() && (!last || mode & 0o7777 == 0o700)) || (!last && st.st_uid == 0)) && (last || mode & 0o022 == 0)
		if !ok {
			_ = c_close(fd)
			return -1
		}
		start = i + 1
	}
	return fd
}

// A root is fresh when it has no entry at all. Reads the directory through a
// duplicate descriptor so the caller's descriptor stays open.
root_is_empty :: proc(root: i32) -> bool {
	fd := c_dup(root)
	if fd < 0 {return false}
	dir := posix.fdopendir(posix.FD(fd))
	if dir == nil {
		_ = c_close(fd)
		return false
	}
	defer posix.closedir(dir)
	// The duplicate shares its offset with the caller's descriptor, so an earlier
	// scan leaves it at the end. Always start from the first entry.
	posix.rewinddir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil {break}
		name := cstring(&entry.d_name[0])
		if name != "." && name != ".." {return false}
	}
	return true
}

Xfer :: enum u8 {
	Ok,
	Missing,
	Unsafe,
	Truncated,
	Extended,
	Digest,
	Write_Failed,
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	used := 0
	for used < len(data) {
		remaining: int = len(data) - used
		n := c_write(fd, raw_data(data[used:]), uint(remaining))
		if n < 0 && c_errno()^ == EINTR {continue}
		if n <= 0 {return false}
		used += n
	}
	return true
}

// Stages bytes: temporary file, sync, exclusive rename, directory sync.
write_file_at :: proc(dir: i32, name, tmp: cstring, data: []u8) -> Xfer {
	fd := i32(posix.openat(posix.FD(dir), tmp, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Write_Failed}
	ok := write_all(fd, data) && c_fsync(fd) == 0
	_ = c_close(fd)
	if !ok || c_renameatx(dir, tmp, dir, name, RENAME_EXCL) != 0 {
		_ = c_unlinkat(dir, tmp, 0)
		return .Write_Failed
	}
	if c_fsync(dir) != 0 {return .Write_Failed}
	return .Ok
}

// Reads a staged file from the opened descriptor, never from its name twice.
// The size, the exact end of file and the digest are checked against the manifest.
read_file_at :: proc(dir: i32, name: cstring, want: int, sha: placement.Digest, out: []u8) -> Xfer {
	if want < 0 || want > len(out) {return .Extended}
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return .Missing}
	defer c_close(fd)
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !private_file(st) {return .Unsafe}
	if int(st.st_size) < want {return .Truncated}
	if int(st.st_size) > want {return .Extended}
	used := 0
	for used < want {
		n := c_read(fd, raw_data(out[used:want]), uint(want - used))
		if n < 0 && c_errno()^ == EINTR {continue}
		if n < 0 {return .Unsafe}
		if n == 0 {return .Truncated}
		used += n
	}
	extra: [1]u8
	if c_read(fd, &extra[0], 1) != 0 {return .Extended}
	if sha256(out[:want]) != sha {return .Digest}
	return .Ok
}

// Removes the staging directory of one attempt. Called only after a verified stop.
remove_attempt :: proc(slot: i32, dir: cstring) {
	fd := open_private_dir(slot, dir, false)
	if fd < 0 {return}
	for name in ([]cstring{"input", "result", ".tmp-input", ".tmp-result"}) {
		_ = c_unlinkat(fd, name, 0)
	}
	_ = c_close(fd)
	_ = c_unlinkat(slot, dir, AT_REMOVEDIR)
}

// Frames over pipes.
send_frame :: proc(fd: i32, payload: []u8) -> bool {
	buf: [MAX_FRAME + 4]u8
	n := encode_frame(payload, buf[:])
	if n == 0 {return false}
	return write_all(fd, buf[:n])
}

// One bounded read into the reader. Waits at most timeout_ms for data.
pump :: proc(r: ^Reader, timeout_ms: int) -> Read_Status {
	pfd := Pollfd {
		fd     = r.fd,
		events = POLLIN,
	}
	rc := c_poll(&pfd, 1, c.int(timeout_ms))
	if rc < 0 {
		if c_errno()^ == EINTR {return .More}
		return .Bad
	}
	if rc == 0 {return .More}
	space := len(r.buf) - r.n
	if space == 0 {return .Bad}
	n := c_read(r.fd, raw_data(r.buf[r.n:]), uint(space))
	if n < 0 {
		if c_errno()^ == EINTR {return .More}
		return .Bad
	}
	if n == 0 {return .Eof}
	r.n += n
	return .Frame
}

// A spawned worker. The parent keeps only the two pipe ends it needs.
Spawned :: struct {
	pid:        i32,
	to_child:   i32,
	from_child: i32,
}

// Starts the pinned image directly with fixed private arguments, an empty
// environment, null standard streams and exactly three inherited descriptors:
// 3 reads commands, 4 writes replies and 5 is the locked lifetime file. Every other
// descriptor is closed by default. The working directory is the private slot directory.
spawn_child :: proc(img: ^Image, slot_dir: i32, lock_fd: i32) -> (Spawned, bool) {
	to_child, from_child: [2]c.int
	if c_pipe(&to_child) != 0 {return {}, false}
	if c_pipe(&from_child) != 0 {
		_ = c_close(to_child[0])
		_ = c_close(to_child[1])
		return {}, false
	}
	// High source numbers cannot collide with the fixed targets 3, 4 and 5.
	// The directory descriptor also moves up. A parent number of 3 to 5 would be
	// replaced by a dup2 action before the working directory is changed.
	h_cmd, h_reply, h_lock, h_dir := c.int(200), c.int(201), c.int(202), c.int(203)
	good := c_dup2(to_child[0], h_cmd) == h_cmd && c_dup2(from_child[1], h_reply) == h_reply && c_dup2(lock_fd, h_lock) == h_lock &&
	        c_dup2(slot_dir, h_dir) == h_dir
	_ = c_close(to_child[0])
	_ = c_close(from_child[1])
	cleanup :: proc(fds: ..c.int) {
		for fd in fds {_ = c_close(fd)}
	}
	if !good {
		cleanup(to_child[1], from_child[0], h_cmd, h_reply, h_lock, h_dir)
		return {}, false
	}
	actions, attr: rawptr
	pid: c.int
	ok := c_actions_init(&actions) == 0
	if ok {
		defer _ = c_actions_destroy(&actions)
		ok = c_attr_init(&attr) == 0
		if ok {
			defer _ = c_attr_destroy(&attr)
			ok = c_attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT) == 0 && c_actions_fchdir(&actions, h_dir) == 0 &&
			     c_actions_dup2(&actions, h_cmd, 3) == 0 && c_actions_dup2(&actions, h_reply, 4) == 0 &&
			     c_actions_dup2(&actions, h_lock, 5) == 0 &&
			     c_actions_open(&actions, 0, "/dev/null", 0, 0) == 0 && c_actions_open(&actions, 1, "/dev/null", 1, 0) == 0 &&
			     c_actions_open(&actions, 2, "/dev/null", 1, 0) == 0
			if ok {
				argv := [4]cstring{image_cpath(img), "worker", "__child", nil}
				envp := [1]cstring{nil}
				ok = c_spawn(&pid, image_cpath(img), &actions, &attr, raw_data(argv[:]), raw_data(envp[:])) == 0
			}
		}
	}
	cleanup(h_cmd, h_reply, h_lock, h_dir)
	if !ok {
		cleanup(to_child[1], from_child[0])
		return {}, false
	}
	return Spawned{pid = i32(pid), to_child = to_child[1], from_child = from_child[0]}, true
}

// Reaps a child. True only when the kernel reported this exact process as gone.
reap_now :: proc(pid: i32) -> (done: bool) {
	status: c.int
	if c_waitpid(pid, &status, WNOHANG) != pid {return false}
	last_wait_status = int(status)
	return true
}

// The raw wait status of the most recently reaped child. Only the controller reads it,
// to name the cause of a lost attempt. The controller is single threaded.
last_wait_status: int

// A verified stop of a live child. The worker is first given the chance to exit
// after its stop message, then terminated, then killed. Only a reaped exit counts.
stop_and_reap :: proc(pid: i32) -> bool {
	for _ in 0 ..< 60 {
		if reap_now(pid) {return true}
		_ = c_usleep(5000)
	}
	_ = c_kill(pid, SIGTERM)
	for _ in 0 ..< 60 {
		if reap_now(pid) {return true}
		_ = c_usleep(5000)
	}
	_ = c_kill(pid, SIGKILL)
	for _ in 0 ..< 400 {
		if reap_now(pid) {return true}
		_ = c_usleep(5000)
	}
	return false
}

// Takes the exclusive lifetime lock without waiting. The lock belongs to the open file
// description, so a child that inherited the descriptor keeps it after the parent
// closes its copy. Returns false when another description holds it.
try_lock :: proc(fd: i32) -> bool {
	return c_flock(fd, LOCK_EX | LOCK_NB) == 0
}

// Observations a child reports about itself and the parent verifies.
Facts :: struct {
	pid, ppid: i32,
	env:       int,
	fds:       [64]bool,
	cpu, nofile, fsize, core: u64,
	image:     placement.Digest,
}

// Applies the hard limits, then reads back what is in effect.
apply_limits :: proc() -> bool {
	limits := [?]struct {
		res: c.int,
		val: u64,
	}{{RLIMIT_CPU, LIMIT_CPU}, {RLIMIT_NOFILE, LIMIT_NOFILE}, {RLIMIT_FSIZE, LIMIT_FSIZE}, {RLIMIT_CORE, LIMIT_CORE}}
	for l in limits {
		lim := Rlimit{cur = l.val, max = l.val}
		if c_setrlimit(l.res, &lim) != 0 {return false}
	}
	return true
}

observe :: proc(f: ^Facts) {
	f.pid = i32(c_getpid())
	f.ppid = i32(c_getppid())
	// The environment the controller handed over is the vector the kernel placed
	// right after argv's terminating null. Library initializers such as CoreFoundation
	// may setenv into the live environ later, which says nothing about the spawn.
	// Count the original vector so only what the parent passed is judged.
	if args, is_args := runtime.args__.([]cstring); is_args {
		argv := raw_data(args)
		if argv != nil {
			first := len(args) + 1
			for f.env < 4096 && argv[first + f.env] != nil {f.env += 1}
		}
	}
	for fd in 0 ..< len(f.fds) {
		st: posix.stat_t
		f.fds[fd] = posix.fstat(posix.FD(fd), &st) == .OK
	}
	read_limit :: proc(res: c.int) -> u64 {
		lim: Rlimit
		if c_getrlimit(res, &lim) != 0 || lim.cur != lim.max {return max(u64)}
		return lim.cur
	}
	f.cpu = read_limit(RLIMIT_CPU)
	f.nofile = read_limit(RLIMIT_NOFILE)
	f.fsize = read_limit(RLIMIT_FSIZE)
	f.core = read_limit(RLIMIT_CORE)
}

// The environment, descriptors and limits the contract requires of a child.
facts_ok :: proc(f: ^Facts) -> bool {
	return facts_reason(f) == ""
}

// The first contract violation as a stable reason, or an empty string.
facts_reason :: proc(f: ^Facts) -> string {
	if f.env != 0 {return "child environment is not empty"}
	if f.cpu != LIMIT_CPU || f.nofile != LIMIT_NOFILE || f.fsize != LIMIT_FSIZE || f.core != LIMIT_CORE {return "child limits differ from the policy"}
	for open, fd in f.fds {
		if open != (fd <= 5) {return "child holds unexpected descriptors"}
	}
	return ""
}

// The private child entry may only run under a controller. It needs null
// standard streams, pipes on 3 and 4 and a regular file on 5.
entry_is_private :: proc() -> bool {
	st: posix.stat_t
	for fd in 0 ..< 3 {
		if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISCHR(st.st_mode) {return false}
	}
	for fd in 3 ..< 5 {
		if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISFIFO(st.st_mode) {return false}
	}
	return posix.fstat(posix.FD(5), &st) == .OK && posix.S_ISREG(st.st_mode)
}

ignore_sigpipe :: proc() {
	// SIG_IGN is the ABI value 1 stored in a handler slot; posix.SIG_IGN is a rawptr.
	ignore := transmute(proc "c" (_: posix.Signal))(uintptr(posix.SIG_IGN))
	_ = posix.signal(.SIGPIPE, ignore)
}

private_umask :: proc() {
	_ = c_umask(0o077)
}

// A private temporary directory for tests and fixtures below an existing one.
// The name is a fixed prefix plus 16 random hex digits.
make_dir_below :: proc(parent: i32, prefix: string, name_out: []u8) -> i32 {
	random: [8]u8
	random_bytes(random[:])
	if len(name_out) < len(prefix) + 17 {return -1}
	copy(name_out, prefix)
	hex_into(name_out[len(prefix):], random[:])
	name_out[len(prefix) + 16] = 0
	return open_private_dir(parent, cstring(raw_data(name_out)), true)
}
