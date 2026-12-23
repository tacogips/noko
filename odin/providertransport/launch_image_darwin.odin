#+build darwin
package providertransport

// Same-executable image identity and the private helper spawn on Darwin
// (docs/migration/noko-transport-launch.md). Nothing here takes a path,
// helper name or environment from a caller. The running image is resolved
// internally, pinned by an O_RDONLY descriptor, compared by device and inode
// and tied to a live dynamic code identity. The helper starts suspended with an
// empty environment and exactly one inherited descriptor.
//
// Residual gaps, kept open for shipping package review: the launcher does not
// detect a writable install location, Hardened Runtime or the signing identity,
// and posix_spawn executes by path, so the pin is checked against the image
// that actually runs but cannot make the path to exec atomic.

import "core:c"
import CF "core:sys/darwin/CoreFoundation"
import px "core:sys/posix"

foreign import lic "system:c"
foreign import lisec "system:Security.framework"
foreign import licf "system:CoreFoundation.framework"

@(private)
HELPER_ARG :: "--noko-trust-helper-v1"
@(private)
HELPER_PREFIX :: "--noko-trust-helper"
@(private)
HELPER_FD :: 3
@(private)
HELPER_FD_LIMIT :: 256 // every descriptor above HELPER_FD must be closed
@(private)
PATH_CAP :: 1024

@(private)
POSIX_SPAWN_SETSIGDEF :: 0x04
@(private)
POSIX_SPAWN_SETSIGMASK :: 0x08
@(private)
POSIX_SPAWN_START_SUSPENDED :: 0x80
@(private)
POSIX_SPAWN_CLOEXEC_DEFAULT :: 0x4000

@(private)
O_RDONLY :: 0
@(private)
O_RDWR :: 2
@(private)
O_CLOEXEC :: 0x01000000
@(private)
F_GETFD :: 1
@(private)
F_DUPFD_CLOEXEC :: 67
@(private)
EBADF :: 9
@(private)
SIGPIPE :: 13
@(private)
SIGSTOP :: 17
@(private)
SIGCONT :: 19
@(private)
SO_TYPE :: 0x1008
@(private)
PROC_PIDTBSDINFO :: 3
@(private)
SEC_CS_SIGNING_INFORMATION :: 2
@(private)
CF_NUMBER_SINT32 :: 3

@(private)
S_IFMT :: 0o170000
@(private)
S_IFREG :: 0o100000
@(private)
S_IFSOCK :: 0o140000
@(private)
S_IFCHR :: 0o020000

// Darwin struct stat with 64 bit inodes.
@(private)
Stat :: struct {
	dev:     i32,
	mode:    u16,
	nlink:   u16,
	ino:     u64,
	uid:     u32,
	gid:     u32,
	rdev:    i32,
	atime:   [2]i64,
	mtime:   [2]i64,
	ctime:   [2]i64,
	btime:   [2]i64,
	size:    i64,
	blocks:  i64,
	blksize: i32,
	flags:   u32,
	gen:     u32,
	lspare:  i32,
	qspare:  [2]i64,
}

// proc_bsdinfo from <sys/proc_info.h>, flavor PROC_PIDTBSDINFO.
@(private)
Proc_Bsdinfo :: struct {
	flags:      u32,
	status:     u32,
	xstatus:    u32,
	pid:        u32,
	ppid:       u32,
	uid:        u32,
	gid:        u32,
	ruid:       u32,
	rgid:       u32,
	svuid:      u32,
	svgid:      u32,
	rfu1:       u32,
	comm:       [16]u8,
	name:       [32]u8,
	nfiles:     u32,
	pgid:       u32,
	pjobc:      u32,
	tdev:       u32,
	tpgid:      u32,
	nice:       i32,
	start_sec:  u64,
	start_usec: u64,
}

@(default_calling_convention = "c")
foreign lic {
	@(private, link_name = "posix_spawn")
	ln_spawn :: proc(pid: ^c.int, path: cstring, actions: ^rawptr, attr: ^rawptr, argv: [^]cstring, envp: [^]cstring) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	ln_actions_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	ln_actions_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	ln_actions_dup2 :: proc(a: ^rawptr, fd, target: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	ln_actions_open :: proc(a: ^rawptr, fd: c.int, path: cstring, flags: c.int, mode: u16) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	ln_attr_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	ln_attr_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	ln_attr_flags :: proc(a: ^rawptr, flags: c.short) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigmask")
	ln_attr_mask :: proc(a: ^rawptr, set: ^u32) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigdefault")
	ln_attr_default :: proc(a: ^rawptr, set: ^u32) -> c.int ---
	@(private, link_name = "_NSGetExecutablePath")
	ln_exe_path :: proc(buf: [^]u8, size: ^u32) -> c.int ---
	@(private, link_name = "_NSGetEnviron")
	ln_environ :: proc() -> ^[^]cstring ---
	@(private, link_name = "getpid")
	ln_getpid :: proc() -> c.int ---
	@(private, link_name = "getppid")
	ln_getppid :: proc() -> c.int ---
	@(private, link_name = "getuid")
	ln_getuid :: proc() -> u32 ---
	@(private, link_name = "geteuid")
	ln_geteuid :: proc() -> u32 ---
	@(private, link_name = "getgid")
	ln_getgid :: proc() -> u32 ---
	@(private, link_name = "getegid")
	ln_getegid :: proc() -> u32 ---
	@(private, link_name = "arc4random_buf")
	ln_random :: proc(buf: rawptr, n: uint) ---
	@(private, link_name = "signal")
	ln_signal :: proc(sig: c.int, handler: rawptr) -> rawptr ---
	@(private, link_name = "proc_pidpath")
	ln_pidpath :: proc(pid: c.int, buf: rawptr, size: u32) -> c.int ---
	@(private, link_name = "proc_pidinfo")
	ln_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buf: rawptr, size: c.int) -> c.int ---
}

when ODIN_ARCH == .amd64 {
	@(default_calling_convention = "c")
	foreign lic {
		@(private, link_name = "fstat$INODE64")
		ln_fstat :: proc(fd: c.int, st: ^Stat) -> c.int ---
		@(private, link_name = "stat$INODE64")
		ln_stat :: proc(path: cstring, st: ^Stat) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign lic {
		@(private, link_name = "fstat")
		ln_fstat :: proc(fd: c.int, st: ^Stat) -> c.int ---
		@(private, link_name = "stat")
		ln_stat :: proc(path: cstring, st: ^Stat) -> c.int ---
	}
}

@(default_calling_convention = "c")
foreign lisec {
	@(private, link_name = "SecCodeCopySelf")
	ln_code_self :: proc(flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopyGuestWithAttributes")
	ln_code_guest :: proc(host: rawptr, attrs: rawptr, flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecCodeCheckValidity")
	ln_code_valid :: proc(code: rawptr, flags: u32, requirement: rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopySigningInformation")
	ln_code_info :: proc(code: rawptr, flags: u32, out: ^rawptr) -> i32 ---
}

foreign lisec {
	@(private, link_name = "kSecGuestAttributePid")
	ln_attr_pid_key: rawptr
	@(private, link_name = "kSecCodeInfoUnique")
	ln_info_unique_key: rawptr
}

@(default_calling_convention = "c")
foreign licf {
	@(private, link_name = "CFDictionaryCreate")
	ln_dict_create :: proc(alloc: rawptr, keys: ^rawptr, values: ^rawptr, n: int, key_cbs: rawptr, value_cbs: rawptr) -> rawptr ---
	@(private, link_name = "CFDictionaryGetValue")
	ln_dict_get :: proc(dict: rawptr, key: rawptr) -> rawptr ---
}

@(private)
CODE_HASH_MAX :: 64

// The pinned running image. The descriptor is O_RDONLY and close on exec.
@(private)
Image :: struct {
	path:     [PATH_CAP]u8, // resolved absolute path, nul terminated
	fd:       c.int,
	dev:      i32,
	ino:      u64,
	hash:     [CODE_HASH_MAX]u8, // active code identity (CDHash)
	hash_len: int,
}

@(private)
image_close :: proc(img: ^Image) {
	if img.fd >= 0 {
		_ = c_close(img.fd)
		img.fd = -1
	}
}

// Validates one live code object and copies its active CDHash.
@(private)
code_hash :: proc(code: rawptr, out: ^[CODE_HASH_MAX]u8) -> (n: int, ok: bool) {
	if ln_code_valid(code, 0, nil) != 0 { return 0, false }
	info: rawptr
	if ln_code_info(code, SEC_CS_SIGNING_INFORMATION, &info) != 0 || info == nil { return 0, false }
	defer CFRelease(info)
	data := ln_dict_get(info, ln_info_unique_key)
	if data == nil { return 0, false }
	l := CFDataGetLength(data)
	p := CFDataGetBytePtr(data)
	if l <= 0 || l > CODE_HASH_MAX || p == nil { return 0, false }
	copy(out[:], ([^]u8)(p)[:l])
	return l, true
}

@(private)
self_hash :: proc(out: ^[CODE_HASH_MAX]u8) -> (n: int, ok: bool) {
	code: rawptr
	if ln_code_self(0, &code) != 0 || code == nil { return 0, false }
	defer CFRelease(code)
	return code_hash(code, out)
}

// Dynamic identity of the process with this PID, taken from the OS code
// object of that process and not from its path or its own report.
@(private)
pid_hash :: proc(pid: c.int, out: ^[CODE_HASH_MAX]u8) -> (n: int, ok: bool) {
	if pid <= 0 { return 0, false }
	value := i32(pid)
	num := CF.NumberCreate(nil, .SInt32Type, &value)
	if num == nil { return 0, false }
	keys := [1]rawptr{ln_attr_pid_key}
	vals := [1]rawptr{rawptr(num)}
	attrs := ln_dict_create(nil, &keys[0], &vals[0], 1, rawptr(&CF.kTypeDictionaryKeyCallBacks), rawptr(&CF.kTypeDictionaryValueCallBacks))
	CFRelease(rawptr(num))
	if attrs == nil { return 0, false }
	defer CFRelease(attrs)
	guest: rawptr
	if ln_code_guest(nil, attrs, 0, &guest) != 0 || guest == nil { return 0, false }
	defer CFRelease(guest)
	return code_hash(guest, out)
}

// Resolves, pins and identifies the running executable. Any ambiguity fails.
@(private)
image_open :: proc(img: ^Image) -> bool {
	img^ = Image{fd = -1}
	raw: [PATH_CAP]u8
	size := u32(len(raw))
	if ln_exe_path(raw_data(raw[:]), &size) != 0 { return false } // truncated or unknown
	raw[len(raw) - 1] = 0
	if px.realpath(cstring(raw_data(raw[:])), raw_data(img.path[:])) == nil { return false }
	img.path[len(img.path) - 1] = 0
	if img.path[0] != '/' { return false }
	path := cstring(raw_data(img.path[:]))

	pfd := px.open(path, {.CLOEXEC})
	if pfd < 0 { return false }
	fd := c.int(pfd)
	img.fd = fd
	by_fd, by_path: Stat
	if ln_fstat(fd, &by_fd) != 0 || by_fd.mode & S_IFMT != S_IFREG { image_close(img); return false }
	if ln_stat(path, &by_path) != 0 || by_path.dev != by_fd.dev || by_path.ino != by_fd.ino {
		image_close(img)
		return false
	}
	img.dev, img.ino = by_fd.dev, by_fd.ino
	n, ok := self_hash(&img.hash)
	if !ok {
		image_close(img)
		return false
	}
	img.hash_len = n
	return true
}

// True when the process with this PID currently executes the same file and
// carries the same validated dynamic code identity as the pinned image.
@(private)
image_runs_in :: proc(img: ^Image, pid: c.int) -> bool {
	path: [PATH_CAP]u8
	n := ln_pidpath(pid, raw_data(path[:]), u32(len(path)))
	if n <= 0 || int(n) >= len(path) { return false }
	path[n] = 0
	file: Stat
	if ln_stat(cstring(raw_data(path[:])), &file) != 0 || file.dev != img.dev || file.ino != img.ino { return false }
	hash: [CODE_HASH_MAX]u8
	hn, ok := pid_hash(pid, &hash)
	if !ok || hn != img.hash_len { return false }
	for i in 0 ..< hn {
		if hash[i] != img.hash[i] { return false }
	}
	return true
}

@(private)
bsd_info :: proc(pid: c.int) -> (info: Proc_Bsdinfo, ok: bool) {
	got := ln_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size_of(info))
	if got != size_of(info) || info.pid != u32(pid) { return {}, false }
	return info, true
}

// Binds the returned direct child to this process and the pinned image before
// it may run: parentage, process instance (start time) and executing image.
@(private)
child_verified :: proc(img: ^Image, pid: c.int) -> bool {
	first, ok := bsd_info(pid)
	if !ok || first.ppid != u32(ln_getpid()) { return false }
	if !image_runs_in(img, pid) { return false }
	second, again := bsd_info(pid)
	return again && second.ppid == first.ppid && second.start_sec == first.start_sec && second.start_usec == first.start_usec
}

// The privilege of this process must not change across the helper boundary.
@(private)
privilege_plain :: proc() -> bool {
	return ln_getuid() == ln_geteuid() && ln_getgid() == ln_getegid()
}

// Starts the suspended helper from the pinned image. The helper owns
// descriptors 0 to 2 as /dev/null and descriptor 3 as the one channel end.
// Everything else is closed by CLOEXEC_DEFAULT. The environment is empty.
// The PID output is meaningful only when this returns zero.
@(private)
spawn_helper :: proc(img: ^Image, source: c.int) -> (pid: c.int, rc: c.int) {
	actions, attr: rawptr
	if ln_actions_init(&actions) != 0 { return 0, -1 }
	defer ln_actions_destroy(&actions)
	if ln_attr_init(&attr) != 0 { return 0, -1 }
	defer ln_attr_destroy(&attr)

	for fd in 0 ..< 3 {
		if ln_actions_open(&actions, c.int(fd), "/dev/null", O_RDWR, 0) != 0 { return 0, -1 }
	}
	if source <= HELPER_FD || ln_actions_dup2(&actions, source, HELPER_FD) != 0 { return 0, -1 }

	empty: u32 = 0
	reset := ~(u32(1) << 8 | u32(1) << 16) // every signal but KILL and STOP
	if ln_attr_mask(&attr, &empty) != 0 || ln_attr_default(&attr, &reset) != 0 { return 0, -1 }
	flags := POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
	if ln_attr_flags(&attr, c.short(flags)) != 0 { return 0, -1 }

	path := cstring(raw_data(img.path[:]))
	argv := [3]cstring{path, HELPER_ARG, nil}
	envp := [1]cstring{nil}
	spawned: c.int
	rc = ln_spawn(&spawned, path, &actions, &attr, &argv[0], &envp[0])
	if rc != 0 { return 0, rc }
	return spawned, 0
}
