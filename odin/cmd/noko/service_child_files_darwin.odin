#+build darwin
package main

import local "../../servicemanifest/local"
import sm "../../servicemanifest"
import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import service_child_files_libc "system:System"

@(default_calling_convention = "c")
foreign service_child_files_libc {
	@(private = "file", link_name = "flock")
	sc_flock :: proc(fd: posix.FD, mode: i32) -> i32 ---
}

@(private)
SC_COPY :: "list"
@(private)
SC_PRIVATE_BITS :: posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
@(private)
SC_SPECIAL_BITS :: posix.mode_t{.ISUID, .ISGID, .ISVXT}

@(private)
Service_Child_Policy :: struct {
	fd: posix.FD,
	path: string, // borrows the caller's path buffer
}

@(private)
service_child_join :: proc(buf: []byte, parent, suffix: string) -> (string, bool) {
	n := len(parent) + len(suffix)
	if n >= len(buf) {return "", false}
	copy(buf, parent)
	copy(buf[len(parent):], suffix)
	buf[n] = 0
	return string(buf[:n]), true
}

@(private)
service_child_path :: proc(fd: posix.FD, buf: ^[1025]byte) -> (string, bool) {
	buf^ = {}
	if posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(50), &buf[0]) != 0 ||
	   buf[len(buf)-1] != 0 {return "", false}
	path := string(cstring(&buf[0]))
	return path, service_root_clean_ok(path)
}

@(private)
service_child_at_path :: proc(fd: posix.FD, expected: string) -> bool {
	buf: [1025]byte
	path, ok := service_child_path(fd, &buf)
	return ok && path == expected
}

@(private)
service_child_contains :: proc(parent, child: string) -> bool {
	return parent == child || (len(child) > len(parent) && child[len(parent)] == '/' &&
		strings.has_prefix(child, parent))
}

@(private)
service_child_same :: proc(a, b: ^posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

// An ancestor could otherwise exchange the absolute name after the final
// identity check. Sticky writable directories protect root's and our names.
@(private)
service_child_protected_path :: proc(dir: posix.FD) -> bool {
	current := posix.FD(posix.fcntl(dir, .DUPFD_CLOEXEC, i32(3)))
	if current < 0 {return false}
	defer if current >= 0 {_ = posix.close(current)}
	for _ in 0 ..< SERVICE_ROOT_MAX / 2 {
		st, parent: posix.stat_t
		if posix.fstat(current, &st) != .OK || (st.st_uid != 0 && st.st_uid != posix.geteuid()) ||
		   (st.st_mode & {.IWGRP, .IWOTH} != {} && .ISVXT not_in st.st_mode) {return false}
		next := posix.openat(current, "..", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next < 0 {return false}
		closed := posix.close(current) == .OK
		current = next
		if !closed || posix.fstat(current, &parent) != .OK {return false}
		if service_child_same(&st, &parent) {
			closed = posix.close(current) == .OK
			current = -1
			return closed
		}
	}
	return false
}

@(private)
service_child_policy_open :: proc(home, root_path: string, buf: ^[1025]byte) -> (Service_Child_Policy, string) {
	absent := Service_Child_Policy{fd = -1}
	if !service_root_clean_ok(home) {return absent, "denied"}
	app, fits := service_child_join(buf[:], home, "/.noko")
	if !fits {return absent, "denied"}
	path, fits_path := service_child_join(buf[:], app, "/service")
	if !fits_path {return absent, "denied"}
	if service_child_contains(root_path, path) || service_child_contains(path, root_path) {
		return absent, "denied"
	}
	application, aerr := local.open_root(app)
	if aerr == .Missing_File {return absent, ""}
	if aerr != .None {return absent, "denied"}
	app_fd := posix.FD(application.fd)
	defer local.close_root(&application)
	st: posix.stat_t
	if posix.fstat(app_fd, &st) != .OK || st.st_mode & (SC_PRIVATE_BITS | SC_SPECIAL_BITS) != {} ||
	   !service_child_at_path(app_fd, app) {return absent, "denied"}
	fd := posix.openat(app_fd, "service", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return absent, "" if posix.errno() == .ENOENT else "denied"}
	if posix.fstat(fd, &st) != .OK || st.st_uid != posix.geteuid() ||
	   st.st_mode & (SC_PRIVATE_BITS | SC_SPECIAL_BITS) != {} ||
	   !service_child_at_path(fd, path) || !service_child_protected_path(fd) {
		_ = posix.close(fd)
		return absent, "denied"
	}
	return {fd, path}, ""
}

@(private)
service_child_policy_lock :: proc(policy: Service_Child_Policy, owner: posix.FD, start: time.Tick) -> string {
	for {
		if code := service_child_stop(owner, start); code != "" {return code}
		if sc_flock(policy.fd, 2 | 4) == 0 {return ""}
		err := posix.errno()
		if err != .EINTR && err != .EWOULDBLOCK {return "io"}
		_ = posix.poll(nil, 0, 20)
	}
}

@(private)
service_child_policy_unlock :: proc(policy: Service_Child_Policy) -> bool {
	for {
		if sc_flock(policy.fd, 8) == 0 {return true}
		if posix.errno() != .EINTR {return false}
	}
}

@(private)
service_child_read :: proc(fd: posix.FD, out: []byte) -> bool {
	at := 0
	for at < len(out) {
		n := int(posix.read(fd, raw_data(out[at:]), uint(len(out)) - uint(at)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		at += n
	}
	return true
}

@(private)
service_child_eof :: proc(fd: posix.FD) -> bool {
	byte: u8
	for {
		n := posix.read(fd, &byte, 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		return n == 0
	}
}

@(private)
service_child_trusted_file :: proc(st: ^posix.stat_t) -> bool {
	return posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() &&
		st.st_nlink == 1 && st.st_mode & (SC_PRIVATE_BITS | SC_SPECIAL_BITS) == {}
}

@(private)
service_child_same_file :: proc(a, b: ^posix.stat_t) -> bool {
	return service_child_same(a, b) && a.st_size == b.st_size && a.st_mode == b.st_mode &&
		a.st_uid == b.st_uid && a.st_nlink == b.st_nlink &&
		a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

// Call with the directory lock held. Editors use the same stable directory
// inode for policy replacement and withdrawal.
@(private)
service_child_policy_digest :: proc(policy: Service_Child_Policy) -> (sm.Digest, string) {
	if !service_child_at_path(policy.fd, policy.path) {return {}, "denied"}
	dir_stat: posix.stat_t
	if posix.fstat(policy.fd, &dir_stat) != .OK {return {}, "io"}
	if dir_stat.st_uid != posix.geteuid() || dir_stat.st_mode & (SC_PRIVATE_BITS | SC_SPECIAL_BITS) != {} {
		return {}, "denied"
	}
	fd := posix.openat(policy.fd, "list.sha256", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		#partial switch posix.errno() {
		case .ENOENT: return {}, "absent"
		case .ELOOP: return {}, "denied"
		case: return {}, "io"
		}
	}
	before, after, named: posix.stat_t
	line: [65]byte
	code := ""
	if posix.fstat(fd, &before) != .OK {
		code = "io"
	} else if !service_child_trusted_file(&before) || before.st_size != len(line) {
		code = "denied"
	} else if !service_child_read(fd, line[:]) || !service_child_eof(fd) || posix.fstat(fd, &after) != .OK {
		code = "io"
	} else if posix.fstatat(policy.fd, "list.sha256", &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !service_child_same_file(&before, &after) || !service_child_same_file(&before, &named) {
		code = "denied"
	}
	if posix.close(fd) != .OK {return {}, "io"}
	if code != "" {return {}, code}
	digest, valid := service_child_digest(string(line[:64]))
	if !valid || line[64] != '\n' {return {}, "denied"}
	return digest, ""
}

@(private)
Service_Child_Copy :: struct {
	dir: Private_Dir,
	file: New_File,
	fd: posix.FD,
	length: int,
}

@(private)
service_child_copy_make :: proc(policy: Service_Child_Policy, bytes: []byte, staged: ^Service_Child_Copy) -> string {
	staged.fd = -1
	dir, ok := private_dir_open(i32(policy.fd), "child-")
	if !ok {return "stage"}
	staged.dir = dir
	staged.length = len(bytes)
	file, copied := create_new_file(dir.fd, SC_COPY, bytes, permissions = posix.mode_t{.IRUSR, .IXUSR})
	staged.file = file
	if !copied {return "stage"}
	staged.fd = posix.openat(posix.FD(dir.fd), SC_COPY, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	return "" if staged.fd >= 0 else "stage"
}

@(private)
service_child_copy_close :: proc(staged: ^Service_Child_Copy, remove_host := File_Write{}) -> bool {
	ok := true
	if staged.fd >= 0 {ok = posix.close(staged.fd) == .OK}
	if staged.file.owned {
		ok = remove_new_file(staged.dir.fd, SC_COPY, staged.file, remove_host) && ok
	}
	if staged.dir.made.owned {
		ok = service_child_holder_close(&staged.dir) && ok
	}
	staged^ = {fd = -1}
	return ok
}

// Capture the directory name before removing it. A replacement is either
// restored exclusively or remains beside the original name for the owner.
@(private = "file")
service_child_holder_close :: proc(dir: ^Private_Dir) -> bool {
	name := private_dir_name(dir)
	aside_buf: [72]byte
	_, fits := service_child_join(aside_buf[:], string(name), ".gone")
	aside := cstring(&aside_buf[0])
	ok := false
	if fits && still_at(dir.parent, name, dir.made) &&
	   dc_renameatx(dir.parent, name, dir.parent, aside, RENAME_EXCL_FLAG) == 0 {
		ok = still_at(dir.parent, aside, dir.made) &&
			posix.unlinkat(posix.FD(dir.parent), aside, {.REMOVEDIR}) == .OK
		if !ok {_ = dc_renameatx(dir.parent, aside, dir.parent, name, RENAME_EXCL_FLAG)}
	}
	return posix.close(posix.FD(dir.fd)) == .OK && ok
}

// Verify the separately opened read-only descriptor, its directory entry and
// the exact absolute name handed to Seatbelt. No writable handle survives.
@(private)
service_child_copy_check :: proc(staged: ^Service_Child_Copy, dir, path: string, expected: sm.Digest) -> bool {
	before, after, named: posix.stat_t
	dir_fd := posix.FD(staged.dir.fd)
	if !still_at(staged.dir.parent, private_dir_name(&staged.dir), staged.dir.made) ||
	   !service_child_at_path(dir_fd, dir) || !service_child_at_path(staged.fd, path) ||
	   posix.fstat(staged.fd, &before) != .OK || !service_child_trusted_file(&before) ||
	   before.st_size != posix.off_t(staged.length) || .IWUSR in before.st_mode || .IXUSR not_in before.st_mode ||
	   u64(before.st_dev) != staged.file.device || u64(before.st_ino) != staged.file.inode {
		return false
	}
	state: sha2.Context_256
	sha2.init_256(&state)
	remaining := staged.length
	block: [16384]byte
	for remaining > 0 {
		count := min(remaining, len(block))
		if !service_child_read(staged.fd, block[:count]) {return false}
		sha2.update(&state, block[:count])
		remaining -= count
	}
	actual: sm.Digest
	sha2.final(&state, actual[:])
	return actual == expected && service_child_eof(staged.fd) &&
		posix.fstat(staged.fd, &after) == .OK &&
		posix.fstatat(dir_fd, SC_COPY, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		service_child_same_file(&before, &after) && service_child_same_file(&before, &named)
}
