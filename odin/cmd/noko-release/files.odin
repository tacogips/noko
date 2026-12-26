#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// How long a version command may run.
VERSION_TIMEOUT :: 10 * time.Second
MAX_VERSION_OUTPUT :: 256

Fault :: enum u8 {
	None,
	Read,
	Write,
	Exists,
	Too_Large,
	Out_Of_Memory,
	Version_Run,
	Changed,
	Cleanup,
	Workspace,
	Close,
}

Outcome :: enum u8 {
	Written,
	Unchanged,
}

fault_name :: proc(f: Fault) -> string {
	switch f {
	case .None: return "none"
	case .Read: return "read"
	case .Write: return "write"
	case .Exists: return "exists"
	case .Too_Large: return "too_large"
	case .Out_Of_Memory: return "out_of_memory"
	case .Version_Run: return "version_run"
	case .Changed: return "changed"
	case .Cleanup: return "cleanup"
	case .Workspace: return "workspace"
	case .Close: return "close"
	}
	return "unknown"
}

join_path :: proc(parts: []string, allocator: mem.Allocator) -> (string, Fault) {
	out, err := strings.concatenate(parts, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

// A whole regular file of at most `limit` bytes. A link as the last name is
// refused, and so is a file that changes size while it is read. The result
// lives in `allocator`.
read_bounded :: proc(path: string, limit: int, executable: bool, allocator: mem.Allocator) -> ([]u8, Fault) {
	before, before_err := os.lstat(path, allocator)
	if before_err != nil || before.type != .Regular {
		return nil, .Read
	}
	file, open_err := os.open(path, {.Read, .Non_Blocking})
	if open_err != nil {
		return nil, .Read
	}
	defer os.close(file)
	info, info_err := os.fstat(file, allocator)
	// The same file that lstat saw, so a link put there in between is refused.
	if info_err != nil || info.type != .Regular || info.inode != before.inode || info.device != before.device {
		return nil, .Read
	}
	if executable && .Execute_User not_in info.mode {
		return nil, .Read
	}
	if info.size < 0 || info.size > i64(limit) {
		return nil, .Too_Large
	}
	size := int(info.size)
	// One byte more than the size shows growth.
	data, make_err := make([]u8, size + 1, allocator)
	if make_err != nil {
		return nil, .Out_Of_Memory
	}
	got := 0
	for got < len(data) {
		n, err := os.read(file, data[got:])
		got += n
		if err == .EOF {
			break
		}
		if err != nil || n <= 0 {
			return nil, .Read
		}
	}
	if got != size {
		return nil, .Read
	}
	return data[:size], .None
}

// Whether fd holds exactly the bytes of data from its current position and then
// ends. The caller has checked the size; the last read notices later growth.
@(private)
same_content :: proc(fd: posix.FD, data: []u8) -> bool {
	chunk: [32 * 1024]u8
	for at := 0; at < len(data); {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || int(n) > len(data) - at || mem.compare(chunk[:n], data[at:at + int(n)]) != 0 {return false}
		at += int(n)
	}
	for {
		n := posix.read(fd, raw_data(chunk[:]), 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		return n == 0
	}
}

// What a test does while an existing entry is compared. Both are optional.
Compare_Hook :: struct {
	data:   rawptr,
	// A regular file was seen at the name and is about to be opened.
	looked: proc(data: rawptr, dir: posix.FD, name: cstring),
	// The opened file has the expected size and nothing was read yet.
	sized:  proc(data: rawptr, dir: posix.FD, name: cstring),
}

// Whether the regular file name below dir, not following a link, holds exactly
// `data`. Anything else is refused before it is opened, and so is a file that
// took the name after the look.
@(private = "file")
holds_at :: proc(dir: posix.FD, name: cstring, data: []u8, hook := Compare_Hook{}) -> bool {
	seen: posix.stat_t
	if posix.fstatat(dir, name, &seen, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISREG(seen.st_mode) {
		return false
	}
	if hook.looked != nil {
		hook.looked(hook.data, dir, name)
	}
	fd := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return false
	}
	info: posix.stat_t
	same := posix.fstat(fd, &info) == .OK && posix.S_ISREG(info.st_mode) && identity_of(info) == identity_of(seen) &&
		i64(info.st_size) == i64(len(data))
	if same {
		if hook.sized != nil {
			hook.sized(hook.data, dir, name)
		}
		same = same_content(fd, data)
	}
	if posix.close(fd) != .OK {
		fmt.eprintf("noko-release: warning: a compared file did not close: %s\n", name)
	}
	return same
}

// The steps of one publication that a test replaces or interrupts. A nil
// procedure means the real step. Paths are for the test only: the publication
// itself goes through the held directories.
Write_Hook :: struct {
	data:      rawptr,
	// The private directory at path exists and is held.
	staged:    proc(data: rawptr, path: string),
	// Just before the exclusive open.
	open:      proc(data: rawptr, path: string),
	// Looks at the descriptor just opened. False refuses it.
	identify:  proc(data: rawptr, path: string, fd: posix.FD) -> bool,
	write:     proc(data: rawptr, fd: posix.FD, bytes: []u8) -> int,
	sync:      proc(data: rawptr, fd: posix.FD) -> bool,
	// Must close fd.
	close:     proc(data: rawptr, fd: posix.FD) -> bool,
	// The staged file is complete and about to be checked for publication.
	publish:   proc(data: rawptr, temporary: string),
	// Checked, and about to be linked or renamed.
	placing:   proc(data: rawptr, temporary: string),
	// A replace has renamed temporary to final.
	published: proc(data: rawptr, temporary, final: string),
	// Around the removal of the staged file.
	removal:   Remove_Hook,
	// Around the removal of the private directory.
	holder:    Remove_Hook,
	// While an existing file is compared.
	compare:   Compare_Hook,
}

// The file an exclusive create made. Only that file may be published or removed.
New_File :: struct {
	owned: bool,
	id:    Identity,
}

// The staged file's name inside its private directory, and where it is moved
// before it is removed.
@(private = "file")
STAGED_NAME :: "stage"
@(private = "file")
STAGED_ASIDE :: ".gone"

// Creates name below dir, which must not exist, and writes, syncs and closes it.
// file.owned says the name was acquired and identified, complete that the whole
// write succeeded. An unidentified file is left where it is.
@(private = "file")
create_new :: proc(dir: posix.FD, name: cstring, path: string, data: []u8, mode: posix.mode_t, hook := Write_Hook{}) -> (file: New_File, complete: bool) {
	if hook.open != nil {
		hook.open(hook.data, path)
	}
	fd := posix.openat(dir, name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, mode)
	if fd < 0 {
		return {}, false
	}
	identified := hook.identify == nil || hook.identify(hook.data, path, fd)
	info: posix.stat_t
	if !identified || posix.fstat(fd, &info) != .OK {
		posix.close(fd)
		return {}, false
	}
	file = {owned = true, id = identity_of(info)}
	written := true
	for at := 0; at < len(data); {
		rest := data[at:]
		n := hook.write(hook.data, fd, rest) if hook.write != nil else int(posix.write(fd, raw_data(rest), len(rest)))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			written = false
			break
		}
		at += n
	}
	if written && !(hook.sync(hook.data, fd) if hook.sync != nil else posix.fsync(fd) == .OK) {
		written = false
	}
	if !(hook.close(hook.data, fd) if hook.close != nil else posix.close(fd) == .OK) {
		written = false
	}
	return file, written
}

// Writes a new private file completely. A failed write leaves the file for the
// caller, who knows what else is in its directory.
@(private)
write_new :: proc(path: string, data: []u8, mode := os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}) -> bool {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil || len(cpath) != len(path) {
		return false
	}
	// The permission bits of core:os are the Unix mode bits.
	_, complete := create_new(posix.AT_FDCWD, cpath, path, data, transmute(posix.mode_t)u16(transmute(u32)mode))
	return complete
}

// The private directory of one publication, made below the output directory.
// lifetime: parent is borrowed from publish, which closes it after
// staging_close; leaf and path live in the allocator of staging_open; fd is
// owned until staging_close.
@(private = "file")
Staging :: struct {
	parent, fd: posix.FD,
	leaf:       cstring,
	path:       string, // for messages and hooks, never used to reach a file
	id:         Identity,
}

// An existing name is not ours and is left alone. A directory that cannot be
// identified as ours is left too.
@(private = "file")
staging_open :: proc(parent: posix.FD, dir, name: string, allocator: mem.Allocator) -> (s: Staging, fault: Fault) {
	digits: [32]u8
	leaf, name_fault := join_path({".", name, ".", fmt.bprintf(digits[:], "%d", os.get_pid()), ".tmp"}, allocator)
	path, path_fault := join_path({dir, "/", leaf}, allocator)
	cleaf, leaf_err := strings.clone_to_cstring(leaf, allocator)
	if name_fault != .None || path_fault != .None || leaf_err != nil {
		return {}, .Out_Of_Memory
	}
	if posix.mkdirat(parent, cleaf, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
		return {}, .Write
	}
	fd := posix.openat(parent, cleaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	info: posix.stat_t
	if fd < 0 || posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
	   info.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {
		if fd >= 0 {posix.close(fd)}
		return {}, .Write
	}
	return {parent, fd, cleaf, path, identity_of(info)}, .None
}

// Whether no other user can rename or remove an entry of ours in dir: the
// directory is ours or root's, and either nobody else may write it or it is
// sticky. This user's own processes are trusted.
@(private = "file")
entries_protected :: proc(dir: posix.FD) -> bool {
	s: posix.stat_t
	return posix.fstat(dir, &s) == .OK && (s.st_uid == posix.geteuid() || s.st_uid == 0) &&
		(s.st_mode & {.IWGRP, .IWOTH} == {} || .ISVXT in s.st_mode)
}

// Removes the private directory only as the verified empty object captured
// under an unused name, so another directory put at its name survives. Where
// others may change names in the parent it is left alone. What remains is
// reported.
@(private = "file")
staging_close :: proc(s: ^Staging, hook := Remove_Hook{}) {
	buffer: [64]u8
	fmt.bprintf(buffer[:len(buffer) - 1], ".noko-gone.%d.%d", os.get_pid(), s.id.inode)
	aside := cstring(raw_data(buffer[:]))
	if !entries_protected(s.parent) || !remove_owned(s.parent, s.leaf, aside, s.id, {.REMOVEDIR}, hook) {
		report_left("staging", s.parent, s.leaf, s.id, s.path)
	}
	if posix.close(s.fd) != .OK {
		fmt.eprintf("noko-release: warning: staging did not close: %s\n", s.path)
	}
}

// One plain name: not empty, not a dot name, without a slash or NUL.
@(private = "file")
single_component :: proc(name: string) -> bool {
	return name != "" && name != "." && name != ".." && strings.index_byte(name, '/') < 0 && strings.index_byte(name, 0) < 0
}

// Puts `data` at dir/name in one step. Without `replace` an existing file is
// never changed: equal bytes are `Unchanged`, others are `Exists`. The output
// directory is held from the first look to the publication, the file is staged
// in a private directory of it, and only what was created is removed.
publish :: proc(dir, name: string, data: []u8, replace: bool, allocator: mem.Allocator, hook := Write_Hook{}) -> (Outcome, Fault) {
	if !single_component(name) {
		return .Written, .Write
	}
	final, final_fault := join_path({dir, "/", name}, allocator)
	leaf, leaf_err := strings.clone_to_cstring(name, allocator)
	cdir, dir_err := strings.clone_to_cstring(dir, allocator)
	if final_fault != .None || leaf_err != nil || dir_err != nil {
		return .Written, .Out_Of_Memory
	}
	parent := posix.open(cdir, {.DIRECTORY, .CLOEXEC})
	if parent < 0 {
		return .Written, .Write
	}
	defer posix.close(parent)
	if replace && holds_at(parent, leaf, data, hook.compare) {
		return .Unchanged, .None
	}
	staging, opened := staging_open(parent, dir, name, allocator)
	if opened != .None {
		return .Written, opened
	}
	defer staging_close(&staging, hook.holder)
	temporary, joined := join_path({staging.path, "/", STAGED_NAME}, allocator)
	if joined != .None {
		return .Written, joined
	}
	if hook.staged != nil {
		hook.staged(hook.data, staging.path)
	}
	staged, complete := create_new(staging.fd, STAGED_NAME, temporary, data, {.IRUSR, .IWUSR, .IRGRP, .IROTH}, hook)
	// Runs before staging_close. A renamed file is consumed and no longer ours.
	armed := staged.owned
	defer if armed {
		remove_owned(staging.fd, STAGED_NAME, STAGED_ASIDE, staged.id, {}, hook.removal)
	}
	if !complete {
		return .Written, .Write
	}
	if hook.publish != nil {
		hook.publish(hook.data, temporary)
	}
	// What is published is what was written here.
	if !is_at(staging.parent, staging.leaf, staging.id) || !is_at(staging.fd, STAGED_NAME, staged.id) {
		return .Written, .Changed
	}
	if hook.placing != nil {
		hook.placing(hook.data, temporary)
	}
	if replace {
		if posix.renameat(staging.fd, STAGED_NAME, staging.parent, leaf) != .OK {
			return .Written, .Write
		}
		armed = false
		if hook.published != nil {
			hook.published(hook.data, temporary, final)
		}
		return .Written, .None
	}
	// link cannot overwrite, unlike rename.
	linked := posix.linkat(staging.fd, STAGED_NAME, staging.parent, leaf, {})
	if linked == .OK {
		return .Written, .None
	}
	if posix.errno() != .EEXIST {
		return .Written, .Write
	}
	if holds_at(staging.parent, leaf, data, hook.compare) {
		return .Unchanged, .None
	}
	return .Written, .Exists
}
