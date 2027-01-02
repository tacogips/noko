#+build darwin
package workerhost

import "core:crypto/sha2"
import "core:bytes"
import "core:fmt"
import "core:sys/posix"

@(private)
desktop_image_stat :: proc(info: posix.stat_t) -> bool {
	mode := transmute(u16)info.st_mode
	return posix.S_ISREG(info.st_mode) && (info.st_uid == 0 || info.st_uid == posix.geteuid()) &&
		mode & 0o022 == 0 && mode & 0o111 != 0 && mode & 0o6000 == 0
}

// The private verb's companion advertises its wire generation in its own
// image. The child still verifies that generation and the complete handshake.
@(private)
DESKTOP_COMPANION_SEAL :: "noko-desktop-job/v1/darwin/prepare-reserved"

@(private)
desktop_image :: proc(img: ^Image) -> bool {
	fd := posix.open(image_cpath(img), {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return false}
	st, after: posix.stat_t
	ok := posix.fstat(fd, &st) == .OK && desktop_image_stat(st) && st.st_size > 0 && st.st_size <= 1<<30
	hash: sha2.Context_256
	sha2.init_256(&hash)
	chunk: [65536 + len(DESKTOP_COMPANION_SEAL)]u8
	overlap := 0
	compatible := false
	for ok {
		n := c_read(i32(fd), raw_data(chunk[overlap:]), uint(len(chunk)) - uint(overlap))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			ok = n == 0 && posix.fstat(fd, &after) == .OK &&
				st.st_dev == after.st_dev && st.st_ino == after.st_ino && st.st_size == after.st_size &&
				st.st_mtim == after.st_mtim && st.st_ctim == after.st_ctim
			break
		}
		sha2.update(&hash, chunk[overlap:overlap+n])
		if !compatible {
			end := overlap + n
			compatible = bytes.index(chunk[:end], transmute([]u8)string(DESKTOP_COMPANION_SEAL)) >= 0
			overlap = min(len(DESKTOP_COMPANION_SEAL)-1, end)
			for i in 0 ..< overlap {chunk[i] = chunk[end-overlap+i]}
		} else {
			overlap = 0
		}
	}
	closed := posix.close(fd) == .OK
	if !ok || !closed || !compatible {return false}
	img.dev, img.ino = u64(st.st_dev), u64(st.st_ino)
	sha2.final(&hash, img.sha[:])
	return true
}

desktop_sibling :: proc() -> (img: Image, ok: bool) {
	tmp: [1024]u8
	size := u32(len(tmp))
	if c_exec_path(raw_data(tmp[:]), &size) != 0 ||
	   c_realpath(cstring(&tmp[0]), &img.path[0]) == nil {return {}, false}
	path := string(cstring(&img.path[0]))
	cut := len(path)
	for cut > 0 && path[cut-1] != '/' {cut -= 1}
	if cut < 2 || cut + len("noko") >= len(img.path) {return {}, false}
	dir: [1024]u8
	copy(dir[:], path[:cut-1])
	info: posix.stat_t
	if posix.lstat(cstring(&dir[0]), &info) != .OK || !posix.S_ISDIR(info.st_mode) ||
	   (info.st_uid != 0 && info.st_uid != posix.geteuid()) || transmute(u16)info.st_mode & 0o022 != 0 {
		return {}, false
	}
	img.path_len = cut + len("noko")
	copy(img.path[cut:], "noko")
	img.path[img.path_len] = 0
	if !desktop_image(&img) {return {}, false}
	return img, true
}

desktop_image_current :: proc(img: ^Image) -> bool {
	current := img^
	return desktop_image(&current) && img.dev == current.dev && img.ino == current.ino && img.sha == current.sha
}

desktop_image_self :: proc() -> (Image, bool) {
	img, ok := pin_image()
	if !ok || !desktop_image_current(&img) {return {}, false}
	return img, true
}

desktop_dir_pin :: proc(fd: i32) -> (Desktop_File, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !private_dir(st) {return {}, false}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

desktop_file_at :: proc(dir: i32, name: cstring, fd: i32) -> (Desktop_File, bool) {
	opened, entry: posix.stat_t
	if posix.fstat(posix.FD(fd), &opened) != .OK || !private_file(opened) ||
	   posix.fstatat(posix.FD(dir), name, &entry, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !private_file(entry) || opened.st_dev != entry.st_dev || opened.st_ino != entry.st_ino {
		return {}, false
	}
	return {u64(opened.st_dev), u64(opened.st_ino)}, true
}

desktop_slot_name :: proc(slot: u8, purpose: string, buf: ^[40]u8) -> cstring {
	buf^ = {}
	_ = fmt.bprintf(buf[:len(buf)-1], "desktop-%d.%s", slot, purpose)
	return cstring(&buf[0])
}

desktop_dup :: proc(fd: i32) -> i32 {
	// Darwin F_DUPFD_CLOEXEC. Sources must sit outside the entire child layout.
	return posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(67), i32(10))
}

desktop_lock :: proc(fd: i32) -> bool {return try_lock(fd)}

desktop_lock_held :: proc(fd: i32) -> bool {
	return c_flock(fd, LOCK_EX | LOCK_NB) != 0 && posix.errno() == .EWOULDBLOCK
}

desktop_spawn :: proc(img: ^Image, argv, env: []cstring, descriptors: []i32) -> (i32, bool) {
	if len(descriptors) != 2 && len(descriptors) != 4 {return 0, false}
	if len(argv) < 4 || argv[len(argv)-1] != nil || len(env) == 0 || env[len(env)-1] != nil {return 0, false}
	room := posix.sysconf(._ARG_MAX)
	if room < 1 {return 0, false}
	// Darwin accounts for strings, terminators and both pointer vectors.
	for words in ([2][]cstring{argv, env}) {
		for word in words {
			size := len(string(word)) + 1 + size_of(cstring) if word != nil else size_of(cstring)
			if i64(size) > room {return 0, false}
			room -= i64(size)
		}
	}
	actions, attr: rawptr
	if c_actions_init(&actions) != 0 {return 0, false}
	defer _ = c_actions_destroy(&actions)
	if c_attr_init(&attr) != 0 {return 0, false}
	defer _ = c_attr_destroy(&attr)
	if c_attr_flags(&attr, SPAWN_CLOEXEC_DEFAULT) != 0 {return 0, false}
	// Output goes directly to the null device. It cannot fill a pipe or leak
	// prompts, argv, environment values or raw provider diagnostics.
	for fd in i32(0)..=2 {
		if c_actions_open(&actions, fd, "/dev/null", 2, 0) != 0 {return 0, false}
	}
	for fd, i in descriptors {
		if fd < 10 || c_actions_dup2(&actions, fd, i32(i+3)) != 0 {return 0, false}
	}
	if !desktop_image_current(img) {return 0, false}
	pid: i32
	if c_spawn(&pid, image_cpath(img), &actions, &attr, raw_data(argv), raw_data(env)) != 0 {return 0, false}
	return pid, pid > 1
}

Desktop_Wait :: enum u8 {Running, Exited, Uncertain}
desktop_wait :: proc(pid: i32) -> (Desktop_Wait, i32) {
	if pid <= 1 {return .Uncertain, 0}
	status: i32
	n := c_waitpid(pid, &status, WNOHANG)
	if n == pid {return .Exited, status}
	if n == 0 || (n < 0 && posix.errno() == .EINTR) {return .Running, 0}
	return .Uncertain, 0
}

desktop_signal :: proc(pid: i32, force: bool) -> bool {
	if pid <= 1 {return false}
	return c_kill(pid, SIGKILL if force else SIGTERM) == 0 || posix.errno() == .ESRCH
}
