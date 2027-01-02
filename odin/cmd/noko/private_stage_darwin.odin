#+build darwin
package main

// Staged publication for the export commands: a file or bundle is written
// inside a private directory that this process made and holds, published from
// there in one rename, and only what was created is ever removed.
//
// Trust boundary: the private directory is mode 0700 and belongs to this user,
// so no other user changes a name inside it. The destination directory may be
// shared, which is why nothing is staged or deleted directly in it, and why the
// private directory itself is removed only where entries_protected holds. This
// user's own processes are trusted.

import "core:crypto"
import "core:fmt"
import "core:sys/posix"
import pdfcli "../../pdfcli"

// The name a single staged file has inside its private directory.
@(private)
PRIVATE_STAGE :: "stage"

// Where a name to be deleted is moved first, inside the same directory.
@(private)
ASIDE_NAME :: ".gone"

@(private = "file")
NOT_OWNER :: posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}

// The steps of one staged publication that a test replaces or interrupts. A nil
// procedure means the real step.
@(private)
File_Write :: struct {
	data:     rawptr,
	// The private directory holder was made below parent and is held.
	staged:   proc(data: rawptr, parent: i32, holder: cstring),
	// Just before the exclusive open of name below dir.
	open:     proc(data: rawptr, dir: i32, name: cstring),
	// Replaces the look at the descriptor just opened.
	identify: proc(data: rawptr, dir: i32, name: cstring, fd: posix.FD, st: ^posix.stat_t) -> bool,
	write:    proc(data: rawptr, fd: posix.FD, bytes: []u8) -> int,
	sync:     proc(data: rawptr, fd: posix.FD) -> bool,
	close:    proc(data: rawptr, fd: posix.FD) -> bool,
	// The staged entry name below dir is complete and about to be published.
	publish:  proc(data: rawptr, dir: i32, name: cstring),
	// Between the look at a name to be removed and its capture.
	remove:   proc(data: rawptr, dir: i32, name: cstring),
	// Before a captured object that is not ours goes back to its name.
	restore:  proc(data: rawptr, dir: i32, name: cstring),
	// The same two points around the removal of the private directory.
	remove_holder:  proc(data: rawptr, dir: i32, name: cstring),
	restore_holder: proc(data: rawptr, dir: i32, name: cstring),
}

// What an exclusive create made. Only that object may be published or removed.
@(private)
New_File :: struct {
	owned:         bool,
	device, inode: u64,
}

// lifetime: parent is borrowed from the caller and outlives the value; fd is
// owned until private_dir_close. name keeps its own NUL terminated bytes.
@(private)
Private_Dir :: struct {
	parent, fd: i32,
	made:       New_File,
	name:       [64]u8,
}

// lifetime: the result points into d.
@(private)
private_dir_name :: proc(d: ^Private_Dir) -> cstring {
	return cstring(raw_data(d.name[:]))
}

// Makes a new private directory below parent and holds it. A directory that
// cannot be identified as ours is left where it is.
@(private)
private_dir_open :: proc(parent: i32, prefix: string, host := File_Write{}) -> (d: Private_Dir, ok: bool) {
	nonce: [8]u8
	crypto.rand_bytes(nonce[:])
	if len(prefix) + 2 * len(nonce) >= len(d.name) {
		return
	}
	d.parent, d.fd = parent, -1
	fmt.bprintf(d.name[:len(d.name) - 1], "%s%02x%02x%02x%02x%02x%02x%02x%02x", prefix, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7])
	if posix.mkdirat(posix.FD(parent), private_dir_name(&d), {.IRUSR, .IWUSR, .IXUSR}) != .OK {
		return
	}
	fd := posix.openat(posix.FD(parent), private_dir_name(&d), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if fd < 0 {
		return
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_uid != posix.geteuid() || st.st_mode & NOT_OWNER != {} {
		_ = posix.close(fd)
		return
	}
	d.fd = i32(fd)
	d.made = {owned = true, device = u64(st.st_dev), inode = u64(st.st_ino)}
	if host.staged != nil {
		host.staged(host.data, parent, private_dir_name(&d))
	}
	return d, true
}

// Whether no other user can rename or remove an entry of ours in dir: the
// directory is ours or root's, and either nobody else may write it or it is
// sticky.
@(private = "file")
entries_protected :: proc(dir: i32) -> bool {
	st: posix.stat_t
	return posix.fstat(posix.FD(dir), &st) == .OK && (st.st_uid == posix.geteuid() || st.st_uid == 0) &&
		(st.st_mode & {.IWGRP, .IWOTH} == {} || .ISVXT in st.st_mode)
}

// Releases the directory and removes it only as the verified empty object
// captured under an unused name, so another directory put at its name survives.
// False means it, or what another writer put there, is left in place.
@(private)
private_dir_close :: proc(d: ^Private_Dir, host := File_Write{}) -> (removed: bool) {
	aside: [len(d.name) + len(ASIDE_NAME) + 1]u8
	fmt.bprintf(aside[:len(aside) - 1], "%s%s", private_dir_name(d), ASIDE_NAME)
	removed = entries_protected(d.parent) && remove_captured(
		d.parent, private_dir_name(d), cstring(raw_data(aside[:])), d.made, {.REMOVEDIR},
		host.data, host.remove_holder, host.restore_holder)
	if posix.close(posix.FD(d.fd)) != .OK {
		_ = pdfcli.write_all(.Err, "warning: a staging directory did not close\n")
	}
	d.fd = -1
	return
}

// Says on standard error that directory/name, the private directory d, was left
// behind, or that where it went is unknown. d.parent has to be open still.
@(private)
report_left :: proc(what, directory: string, d: ^Private_Dir) {
	name := private_dir_name(d)
	where_ := " retained at " if still_at(d.parent, name, d.made) else " moved or changed, location unknown: "
	for part in ([]string{what, where_, directory, "/", string(name), "\n"}) {
		_ = pdfcli.write_all(.Err, part)
	}
}

// Whether name below dir, not following a link, is still the object made.
@(private)
still_at :: proc(dir: i32, name: cstring, made: New_File) -> bool {
	st: posix.stat_t
	return made.owned && posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK &&
		u64(st.st_dev) == made.device && u64(st.st_ino) == made.inode
}

// Creates name below dir, which must not exist, and writes, syncs and closes it.
// file.owned says the name was acquired and identified, complete that the whole
// write succeeded. An unidentified file is left where it is.
@(private)
create_new_file :: proc(
	dir: i32,
	name: cstring,
	bytes: []u8,
	host := File_Write{},
	permissions: Maybe(posix.mode_t) = nil,
) -> (file: New_File, complete: bool) {
	if host.open != nil {
		host.open(host.data, dir, name)
	}
	fd := posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return {}, false
	}
	st: posix.stat_t
	identified := host.identify(host.data, dir, name, fd, &st) if host.identify != nil else posix.fstat(fd, &st) == .OK
	if !identified {
		_ = posix.close(fd)
		return {}, false
	}
	file = {owned = true, device = u64(st.st_dev), inode = u64(st.st_ino)}
	rest := bytes
	for len(rest) > 0 {
		n := host.write(host.data, fd, rest) if host.write != nil else int(posix.write(fd, raw_data(rest), uint(len(rest))))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			break
		}
		rest = rest[n:]
	}
	moded := true
	if mode, given := permissions.?; given {
		moded = posix.fchmod(fd, mode) == .OK
	}
	synced := host.sync(host.data, fd) if host.sync != nil else posix.fsync(fd) == .OK
	closed := host.close(host.data, fd) if host.close != nil else posix.close(fd) == .OK
	return file, len(rest) == 0 && moded && synced && closed
}

// Writes a new private file completely. A failed write leaves the file for the
// caller, who knows what else is in its directory.
@(private)
write_new_file :: proc(dir: i32, name: cstring, bytes: []u8) -> bool {
	_, complete := create_new_file(dir, name, bytes)
	return complete
}

// Moves name to the unused aside name, checks that the captured object is made
// and removes it. Another object goes back to its name, or stays aside: the
// rename back is exclusive, so a new occupant is never replaced. False means
// something is left.
@(private = "file")
remove_captured :: proc(
	dir: i32,
	name, aside: cstring,
	made: New_File,
	flags: posix.AT_Flags,
	data: rawptr,
	before, restore: proc(data: rawptr, dir: i32, name: cstring),
) -> bool {
	if !still_at(dir, name, made) {
		return false
	}
	if before != nil {
		before(data, dir, name)
	}
	if dc_renameatx(dir, name, dir, aside, RENAME_EXCL_FLAG) != 0 {
		return false
	}
	if still_at(dir, aside, made) && posix.unlinkat(posix.FD(dir), aside, flags) == .OK {
		return true
	}
	if restore != nil {
		restore(data, dir, name)
	}
	_ = dc_renameatx(dir, aside, dir, name, RENAME_EXCL_FLAG)
	return false
}

// Removes name only while it is still the file that was created. dir has to be
// private.
@(private)
remove_new_file :: proc(dir: i32, name: cstring, file: New_File, host := File_Write{}) -> bool {
	return remove_captured(dir, name, ASIDE_NAME, file, {}, host.data, host.remove, host.restore)
}
