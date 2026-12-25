package sandbox

// The private folder of one run. The command controls its content, so removal
// works with descriptors only, never builds a path and follows no link.

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private)
FOLDER_PREFIX :: "sandbox-run-"
// Directories deeper than this are first moved up into the private folder.
@(private)
MAX_DEPTH :: 32
@(private)
MAX_PASSES :: 4096
// Bound for a tree that a process outside the group keeps growing.
@(private)
ENTRY_BUDGET :: u64(1) << 26

@(private)
Folder :: struct {
	parent:     posix.FD, // the app root; valid only with has_parent
	dir:        posix.FD, // the folder; valid only with has_dir
	has_parent: bool,
	has_dir:    bool,
	made:       bool, // the folder exists and is ours to remove
	name:       [32]u8, // NUL-terminated
	path:       string, // lifetime: the arena of the Plan
}

@(private)
folder_name :: proc(f: ^Folder) -> cstring {
	return cstring(&f.name[0])
}

@(private)
folder_mode :: proc "contextless" () -> posix.mode_t {
	return transmute(posix.mode_t)u16(0o700)
}

// Creates name inside parent as a 0700 directory and opens it.
@(private)
open_new :: proc(parent: posix.FD, name: cstring) -> (fd: posix.FD, ok: bool) {
	fd = posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return -1, false}
	// The umask may have narrowed it.
	if posix.fchmod(fd, folder_mode()) != .OK {
		posix.close(fd)
		return -1, false
	}
	return fd, true
}

// On failure the folder stays recorded in f, so folder_remove still finds it.
@(private)
folder_create :: proc(f: ^Folder, app_root: cstring, app_path: string, allocator: mem.Allocator) -> Reason {
	parent := posix.open(app_root, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if parent < 0 {return .State_Failed}
	f.parent, f.has_parent = parent, true
	for _ in 0 ..< 4 {
		random: [8]u8
		crypto.rand_bytes(random[:])
		hex := "0123456789abcdef"
		n := copy(f.name[:], FOLDER_PREFIX)
		for b in random {
			f.name[n] = hex[b >> 4]
			f.name[n + 1] = hex[b & 15]
			n += 2
		}
		f.name[n] = 0
		if posix.mkdirat(f.parent, folder_name(f), folder_mode()) == .OK {
			f.made = true
			break
		}
		if posix.errno() != .EEXIST {return .State_Failed}
	}
	if !f.made {return .State_Failed}
	dir, ok := open_new(f.parent, folder_name(f))
	if !ok {return .State_Failed}
	f.dir, f.has_dir = dir, true
	for leaf in ([2]cstring{"home", "tmp"}) {
		if posix.mkdirat(f.dir, leaf, folder_mode()) != .OK {return .State_Failed}
		child, opened := open_new(f.dir, leaf)
		if !opened {return .State_Failed}
		posix.close(child)
	}
	path, err := strings.concatenate({app_path, "/", string(folder_name(f))}, allocator)
	if err != nil {return .Out_Of_Memory}
	f.path = path
	return .None
}

@(private)
Sweep :: struct {
	top:     posix.FD, // the private folder
	changes: u64, // entries removed or moved
	moves:   u64,
	budget:  u64,
}

// Moves a too deep directory into the top folder under a new number.
@(private)
move_up :: proc(s: ^Sweep, parent: posix.FD, name: cstring) {
	for _ in 0 ..< 4 {
		target: [48]u8
		n := copy(target[:], ".noko-sweep-")
		digits: [20]u8
		at := len(digits)
		value := s.moves
		for {
			at -= 1
			digits[at] = '0' + u8(value % 10)
			value /= 10
			if value == 0 {break}
		}
		n += copy(target[n:], digits[at:])
		target[n] = 0
		s.moves += 1
		if posix.renameat(parent, name, s.top, cstring(&target[0])) == .OK {
			s.changes += 1
			return
		}
		// A directory without write permission cannot be moved.
		posix.fchmodat(parent, name, folder_mode(), {.SYMLINK_NOFOLLOW})
	}
}

// Removes what it can inside the directory name of parent. depth is the depth
// of that directory; the private folder is 0.
@(private)
sweep :: proc(s: ^Sweep, parent: posix.FD, name: cstring, depth: int) {
	flags := posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
	fd := posix.openat(parent, name, flags)
	if fd < 0 {
		posix.fchmodat(parent, name, folder_mode(), {.SYMLINK_NOFOLLOW})
		fd = posix.openat(parent, name, flags)
		if fd < 0 {return}
	}
	// Entries of a directory without write permission cannot be removed.
	posix.fchmod(fd, folder_mode())
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return
	}
	defer posix.closedir(dir) // closes fd
	// Removal during a scan can skip entries, so scan until nothing changes.
	for _ in 0 ..< MAX_PASSES {
		before := s.changes
		posix.rewinddir(dir)
		for {
			entry := posix.readdir(dir)
			if entry == nil {break}
			// lifetime: the buffer of dir, until the next readdir of dir.
			child := cstring(&entry.d_name[0])
			if child == "." || child == ".." {continue}
			if s.budget == 0 {return}
			s.budget -= 1
			st: posix.stat_t
			if posix.fstatat(fd, child, &st, {.SYMLINK_NOFOLLOW}) != .OK {continue}
			if !posix.S_ISDIR(st.st_mode) {
				if posix.unlinkat(fd, child, {}) == .OK {s.changes += 1}
			} else if depth >= MAX_DEPTH {
				move_up(s, fd, child)
			} else {
				sweep(s, fd, child, depth + 1)
				if posix.unlinkat(fd, child, {.REMOVEDIR}) == .OK {s.changes += 1}
			}
		}
		if s.changes == before {break}
	}
}

// False when something is left.
@(private)
folder_remove :: proc(f: ^Folder) -> bool {
	if !f.made {return true}
	// The command may have taken every permission from its own folder, and
	// then not even "." could be looked up in it.
	if f.has_dir {posix.fchmod(f.dir, folder_mode())}
	s := Sweep{top = f.dir, budget = ENTRY_BUDGET}
	for _ in 0 ..< MAX_PASSES {
		before := s.changes
		if f.has_dir {sweep(&s, f.dir, ".", 0)}
		if posix.unlinkat(f.parent, folder_name(f), {.REMOVEDIR}) == .OK || posix.errno() == .ENOENT {
			f.made = false
			return true
		}
		if s.changes == before {break}
	}
	return false
}

@(private)
folder_close :: proc(f: ^Folder) {
	if f.has_dir {posix.close(f.dir)}
	if f.has_parent {posix.close(f.parent)}
	f.has_dir, f.has_parent = false, false
}
