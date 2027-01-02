#+build darwin
package gcsweep_remove

// The cleanup record of a custom artifact root, `.noko-cleanup.<id>` beside the
// session directory. It binds the store, the root, the session and the
// directory, so a removal that lost the marker can be finished. An occupant of
// the name is never replaced, and only a record that validates whole is removed.
// Nothing here is used in the default layout.

import darwinfs "../../darwinfs"
import sc "../../sessioncli"
import gsl "../local"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// Session ids start with a letter or a digit, so none can own this name.
@(private = "file")
CLEANUP_PREFIX :: ".noko-cleanup."

// Where a record is written before it is installed. It lives inside an emptied
// directory that still has its marker, so a leftover goes with the next pass.
@(private = "file")
STAGE_NAME :: ".noko-cleanup.stage"

// The header, four numbers, the session id and the store path.
@(private = "file")
RECORD_LIMIT :: gsl.MAX_PATH + sc.SESSION_ID_LIMIT + 128

@(private)
Proof_State :: enum u8 {
	Conflict, // something else holds the name, or it cannot be read
	Absent,
	Valid,
}

@(private)
Proof :: struct {
	state:         Proof_State,
	device, inode: u64, // the recorded directory, for `Valid`
}

@(private)
proves :: proc(proof: Proof, directory: gsl.Stat) -> bool {
	return proof.state == .Valid && proof.device == directory.dev && proof.inode == directory.ino
}

@(private = "file")
record_name :: proc(c: ^gsl.Cname, id: string) -> (name: string, path: cstring, ok: bool) {
	buf: [len(CLEANUP_PREFIX) + sc.SESSION_ID_LIMIT]u8
	if len(id) > sc.SESSION_ID_LIMIT {return "", nil, false}
	n := copy(buf[:], CLEANUP_PREFIX)
	n += copy(buf[n:], id)
	path = gsl.cname(c, string(buf[:n])) or_return
	return string(c.buf[:n]), path, true
}

// The whole content of one record, built in `buf`. The store comes last, so no
// other part can be read as belonging to it.
@(private = "file")
record_text :: proc(buf: []u8, root: gsl.Stat, device, inode: u64, id, store_dir: string) -> (string, bool) {
	numbers: [4][24]u8
	parts := [?]string {
		"noko-cleanup 2\n",
		strconv.write_uint(numbers[0][:], root.dev, 10),
		" ",
		strconv.write_uint(numbers[1][:], root.ino, 10),
		"\n",
		strconv.write_uint(numbers[2][:], device, 10),
		" ",
		strconv.write_uint(numbers[3][:], inode, 10),
		"\n",
		id,
		"\n",
		store_dir,
	}
	n := 0
	for part in parts {
		if len(part) > len(buf) - n {return "", false}
		n += copy(buf[n:], part)
	}
	return string(buf[:n]), true
}

// The directory named on the third line, accepted only when the record of that
// directory is byte for byte `data`.
@(private = "file")
record_directory :: proc(data: string, root: gsl.Stat, id, store_dir: string) -> Proof {
	rest := data
	for _ in 0 ..< 2 {
		end := strings.index_byte(rest, '\n')
		if end < 0 {return {}}
		rest = rest[end + 1:]
	}
	end := strings.index_byte(rest, '\n')
	if end < 0 {return {}}
	line := rest[:end]
	space := strings.index_byte(line, ' ')
	if space < 0 {return {}}
	device, device_ok := strconv.parse_u64(line[:space], 10)
	inode, inode_ok := strconv.parse_u64(line[space + 1:], 10)
	if !device_ok || !inode_ok {return {}}
	buf: [RECORD_LIMIT]u8
	text, built := record_text(buf[:], root, device, inode, id, store_dir)
	if !built || text != data {return {}}
	return {.Valid, device, inode}
}

// Owned, regular, single link and private, and the file that `seen` describes.
@(private = "file")
record_file_ok :: proc(s, seen: gsl.Stat) -> bool {
	return gsl.kind_of(s) == .Regular && s.uid == u32(posix.geteuid()) && s.links == 1 &&
	       s.mode & 0o077 == 0 && s.mode & 0o400 != 0 && s.size <= u64(RECORD_LIMIT) &&
	       s.dev == seen.dev && s.ino == seen.ino && s.size == seen.size
}

// The stage is private in full: exactly owner read and write, and the length
// that was written.
@(private = "file")
stage_file_ok :: proc(s, seen: gsl.Stat, size: int) -> bool {
	return record_file_ok(s, seen) && s.mode & 0o7777 == 0o600 && s.size == u64(size)
}

// What holds the record name of `id`. With `installed`, only that very file
// counts. It allocates nothing.
@(private)
read_record :: proc(root_fd: i32, id, store_dir: string, installed: ^gsl.Stat = nil) -> Proof {
	root, rooted := gsl.stat_fd(root_fd)
	c: gsl.Cname
	name, path, named := record_name(&c, id)
	if !rooted || !named {return {}}
	seen, code := gsl.stat_at(root_fd, name)
	if code == ENOENT {return {state = .Absent}}
	if code != 0 || !record_file_ok(seen, seen) {return {}}
	// The descriptor and the final name below are both compared with `seen`.
	if installed != nil && !record_file_ok(seen, installed^) {return {}}
	if !proceed(.Before_Record_Open, id) {return {}}
	fd := i32(posix.openat(posix.FD(root_fd), path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}}
	defer gsl.close_fd(fd)
	opened, stated := gsl.stat_fd(fd)
	if !stated || !record_file_ok(opened, seen) {return {}}
	// One spare byte detects growth.
	buf: [RECORD_LIMIT + 1]u8
	size := int(opened.size)
	done, read := read_whole(fd, buf[:size + 1], .Record_Read)
	if !read || done != size {return {}}
	current, current_code := gsl.stat_at(root_fd, name)
	if current_code != 0 || !record_file_ok(current, seen) {return {}}
	return record_directory(string(buf[:done]), root, id, store_dir)
}

// Write `text` in full, synced and closed, and move it to `path` in the root
// without replacing anything. `staged` describes the file that was written.
// The stage name is checked against it just before the rename: a rename takes
// whatever holds the name, and only the destination is protected by the flag.
// The family locks keep other removals out between the check and the rename.
@(private = "file")
install_record :: proc(root_fd, directory: i32, path: cstring, text, id: string) -> (staged: gsl.Stat, installed: bool) {
	fd := i32(posix.openat(posix.FD(directory), STAGE_NAME, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return {}, false}
	ok := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK
	done, interruptions := 0, 0
	for ok && done < len(text) {
		room, interrupted := scripted_transfer(.Stage_Write, len(text) - done)
		n := -1
		if !interrupted {
			n = int(posix.write(posix.FD(fd), raw_data(text[done:]), uint(room)))
			interrupted = n < 0 && gcrm_errno()^ == EINTR
		}
		if interrupted {
			if interruptions >= TRANSFER_RETRIES {break}
			interruptions += 1
			continue
		}
		if n <= 0 || n > room {break}
		done += n
		interruptions = 0
	}
	ok = ok && done == len(text) && posix.fsync(posix.FD(fd)) == .OK
	written, stated := gsl.stat_fd(fd)
	ok = ok && stated && stage_file_ok(written, written, len(text))
	if posix.close(posix.FD(fd)) != .OK {ok = false}
	if ok {
		if !proceed(.Before_Install, id) {return {}, false}
		seen, code := gsl.stat_at(directory, STAGE_NAME)
		if code == 0 && stage_file_ok(seen, written, len(text)) &&
		   darwinfs.rename_exclusive(directory, STAGE_NAME, root_fd, path) {
			return written, true
		}
	}
	// Only the stage made here, whole and unchanged, may be removed. Anything
	// else, a partly written one included, stays for the next emptying of the
	// directory, which the marker authorizes.
	seen, code := gsl.stat_at(directory, STAGE_NAME)
	if stated && code == 0 && stage_file_ok(seen, written, len(text)) {
		_ = posix.unlinkat(posix.FD(directory), STAGE_NAME, {})
	}
	return {}, false
}

// Make the record of `held` durable, or keep a matching one. The caller still
// has the marker.
@(private)
publish_record :: proc(root_fd, directory: i32, held: gsl.Stat, id, store_dir: string) -> bool {
	root, rooted := gsl.stat_fd(root_fd)
	c: gsl.Cname
	_, path, named := record_name(&c, id)
	if !rooted || !named {return false}
	buf: [RECORD_LIMIT]u8
	text, built := record_text(buf[:], root, held.dev, held.ino, id, store_dir)
	if !built {return false}
	if read_record(root_fd, id, store_dir).state == .Absent {
		// A record made now is read back as the staged file itself.
		staged, installed := install_record(root_fd, directory, path, text, id)
		if !installed || !proves(read_record(root_fd, id, store_dir, &staged), held) {return false}
	} else if !proves(read_record(root_fd, id, store_dir), held) {
		return false
	}
	return posix.fsync(posix.FD(root_fd)) == .OK && posix.fsync(posix.FD(directory)) == .OK
}

// Drop the record of a directory that is gone. The removal is made durable
// first, and the record is validated again just before its name is unlinked.
@(private)
forget_record :: proc(root_fd: i32, id, store_dir: string) -> bool {
	if !proceed(.Before_Forget, id) {return false}
	if posix.fsync(posix.FD(root_fd)) != .OK {return false}
	if read_record(root_fd, id, store_dir).state != .Valid {return false}
	c: gsl.Cname
	_, path, named := record_name(&c, id)
	if !named || posix.unlinkat(posix.FD(root_fd), path, {}) != .OK {return false}
	return posix.fsync(posix.FD(root_fd)) == .OK
}
