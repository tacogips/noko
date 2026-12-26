package pluginrun

// The private folder of one run: the input file and the copy of the pinned
// program. Nothing named by a plugin is followed through a final link.

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"

FOLDER_PREFIX :: "plugin-run-"
@(private)
FOLDER_NAME_BYTES :: len(FOLDER_PREFIX) + 16
@(private)
INPUT_NAME :: cstring("input")

@(private)
write_all :: proc "contextless" (fd: posix.FD, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(fd, raw_data(data[done:]), uint(left))
		if n > 0 {
			done += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {continue}
		return false
	}
	return true
}

@(private)
read_exact :: proc "contextless" (fd: posix.FD, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.read(fd, raw_data(data[done:]), uint(left))
		if n > 0 {
			done += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {continue}
		return false
	}
	return true
}

@(private)
mode_bits :: proc "contextless" (value: u16) -> posix.mode_t {
	return transmute(posix.mode_t)value
}

// A new folder with a random name, mode 0700, below parent. name receives the
// NUL-terminated spelling.
@(private)
make_folder :: proc(parent: posix.FD, name: ^[FOLDER_NAME_BYTES + 1]u8) -> (dir: posix.FD, ok: bool) {
	for _ in 0 ..< 4 {
		random: [8]u8
		crypto.rand_bytes(random[:])
		digits := "0123456789abcdef"
		n := copy(name[:], FOLDER_PREFIX)
		for b in random {
			name[n], name[n + 1] = digits[b >> 4], digits[b & 15]
			n += 2
		}
		name[n] = 0
		leaf := cstring(&name[0])
		if posix.mkdirat(parent, leaf, mode_bits(0o700)) != .OK {
			if posix.errno() == .EEXIST {continue}
			return -1, false
		}
		dir = posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		// The umask may have narrowed it.
		if dir < 0 || posix.fchmod(dir, mode_bits(0o700)) != .OK {
			if dir >= 0 {posix.close(dir)}
			_ = posix.unlinkat(parent, leaf, {.REMOVEDIR})
			return -1, false
		}
		return dir, true
	}
	return -1, false
}

@(private)
create_at :: proc(dir: posix.FD, name: cstring, data: []u8, mode: u16) -> bool {
	fd := posix.openat(dir, name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, mode_bits(mode))
	if fd < 0 {return false}
	ok := posix.fchmod(fd, mode_bits(mode)) == .OK && write_all(fd, data)
	if posix.close(fd) != .OK {ok = false}
	if !ok {_ = posix.unlinkat(dir, name, {})}
	return ok
}

// The input as an open file without a name. -1 on failure.
@(private)
input_file :: proc(dir: posix.FD, input: []u8) -> posix.FD {
	if !create_at(dir, INPUT_NAME, input, 0o600) {return -1}
	fd := posix.openat(dir, INPUT_NAME, {.NOFOLLOW, .CLOEXEC})
	if posix.unlinkat(dir, INPUT_NAME, {}) != .OK && fd >= 0 {
		posix.close(fd)
		return -1
	}
	return fd
}

// Copies the installed program into dir under name, mode 0500, only when its
// bytes have the expected SHA-256. name must not exist.
@(private)
pin_program :: proc(dir: posix.FD, source: cstring, name: cstring, digest: [32]u8, a: mem.Allocator) -> bool {
	fd := posix.open(source, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {return false}
	if u32(transmute(posix._mode_t)st.st_mode) & 0o111 == 0 {return false}
	if st.st_size < 0 || st.st_size > posix.off_t(MAX_PROGRAM) {return false}
	data, err := make([]u8, int(st.st_size), a)
	if err != nil {return false}
	defer delete(data, a)
	if !read_exact(fd, data) {return false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	expected := digest
	if sum != expected {return false}
	return create_at(dir, name, data, 0o500)
}
