#+build darwin
package gitstep_local

// Files are reached component by component through directory descriptors that
// follow no symbolic link.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import cr "../../commandrun"
import gs ".."

@(private)
F_GETPATH :: 50

@(private)
Seen_File :: struct {
	dev, ino, size:  u64,
	mode, links:     u32,
	mtime_s, mtime_ns, ctime_s, ctime_ns: i64,
}

@(private)
Look :: enum u8 {Found, Missing, Refused}

// The kernel's spelling of an open object equals want byte for byte.
@(private)
spelled :: proc(fd: posix.FD, want: string) -> bool {
	path: [1024]u8
	if posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	return n < len(path) && string(path[:n]) == want
}

// Copies every part behind the first n bytes of buf and returns the new length.
// False when the result would not leave room for a NUL; nothing is cut short.
@(private)
join_into :: proc(buf: []u8, n: int, parts: ..string) -> (int, bool) {
	at := n
	for part in parts {
		if len(part) >= len(buf) - at {return 0, false}
		at += copy(buf[at:], part)
	}
	return at, true
}

// Copies s with a final NUL into buf.
@(private)
c_name :: proc(buf: []u8, s: string) -> (cstring, bool) {
	if len(s) >= len(buf) || strings.index_byte(s, 0) >= 0 {return nil, false}
	copy(buf, s)
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

// The descriptor of an absolute directory. The caller closes it.
@(private)
open_dir :: proc(path: string) -> (posix.FD, bool) {
	if len(path) == 0 || path[0] != '/' {return -1, false}
	fd := posix.open("/", {.DIRECTORY, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, false}
	rest := path[1:]
	for len(rest) > 0 {
		at := strings.index_byte(rest, '/')
		part := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at + 1:]
		name: [1024]u8
		cname, ok := c_name(name[:], part)
		next := posix.FD(-1)
		if ok {next = posix.openat(fd, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})}
		posix.close(fd)
		if next < 0 {return -1, false}
		fd = next
	}
	return fd, true
}

@(private)
seen_of :: proc(st: posix.stat_t) -> Seen_File {
	return {
		dev = u64(u32(st.st_dev)), ino = u64(st.st_ino), size = u64(max(st.st_size, 0)),
		mode = u32(transmute(posix._mode_t)st.st_mode), links = u32(st.st_nlink),
		mtime_s = i64(st.st_mtim.tv_sec), mtime_ns = i64(st.st_mtim.tv_nsec),
		ctime_s = i64(st.st_ctim.tv_sec), ctime_ns = i64(st.st_ctim.tv_nsec),
	}
}

@(private)
MODE_TYPE :: 0o170000
@(private)
MODE_REGULAR :: 0o100000
@(private)
MODE_DIRECTORY :: 0o040000

// One listed file below the repository: a regular file with one link, at most
// MAX_FILE_BYTES, whose stored name is the spelling given. Missing also covers a
// missing parent directory.
@(private)
look :: proc(repo, path: string) -> (Seen_File, Look) {
	root, opened := open_dir(repo)
	if !opened {return {}, .Refused}
	dir := root
	defer posix.close(dir)
	rest := path
	for {
		at := strings.index_byte(rest, '/')
		part := rest if at < 0 else rest[:at]
		name: [1024]u8
		cname, ok := c_name(name[:], part)
		if !ok {return {}, .Refused}
		st: posix.stat_t
		if posix.fstatat(dir, cname, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			return {}, .Missing if posix.errno() == .ENOENT else .Refused
		}
		if at < 0 {
			mode := u32(transmute(posix._mode_t)st.st_mode)
			if mode & MODE_TYPE != MODE_REGULAR || st.st_nlink != 1 || st.st_size > gs.MAX_FILE_BYTES {
				return {}, .Refused
			}
			fd := posix.openat(dir, cname, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if fd < 0 {return {}, .Refused}
			defer posix.close(fd)
			want: [2100]u8
			n := copy(want[:], repo)
			n += copy(want[n:], "/")
			if len(path) > len(want) - n {return {}, .Refused}
			n += copy(want[n:], path)
			if !spelled(fd, string(want[:n])) {return {}, .Refused}
			return seen_of(st), .Found
		}
		next := posix.openat(dir, cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if next < 0 {return {}, .Refused}
		posix.close(dir)
		dir = next
		rest = rest[at + 1:]
	}
}

// Whether anything has the name, without following a final link.
@(private)
exists :: proc(path: string) -> bool {
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return true}
	st: posix.stat_t
	if posix.lstat(cpath, &st) == .OK {return true}
	return posix.errno() != .ENOENT
}

// Where a file operation stands, for the test probe.
@(private)
File_Point :: enum u8 {Sampled, Chunk, Metadata, Chmod, Stale}

// Returning false makes the step at the point fail. fd is the file being read
// at Sampled, the lock that is held at Stale and the file being written
// otherwise.
@(private)
File_Probe :: #type proc(ctx: rawptr, point: File_Point, fd: posix.FD) -> bool

// The time and cancel limits of one copy. The zero limit is already expired.
@(private)
Copy_Control :: struct {
	begun:     time.Tick,
	limit:     time.Duration,
	cancelled: cr.Cancel_Check, // nil during settlement
	ctx:       rawptr, // lifetime: the Host's
	probe:     File_Probe,
	probe_ctx: rawptr, // lifetime: the test's
	write:     Write_Once, // nil selects write(2)
	write_ctx: rawptr, // lifetime: the Host's or the test's
}

@(private)
Copy_Result :: enum u8 {Done, Failed, Changed, Stopped, Expired, Contested}

@(private)
copy_allowed :: proc(c: ^Copy_Control) -> Copy_Result {
	if c.cancelled != nil && c.cancelled(c.ctx) {return .Stopped}
	if time.tick_since(c.begun) >= c.limit {return .Expired}
	return .Done
}

@(private)
passes :: proc(probe: File_Probe, ctx: rawptr, point: File_Point, fd: posix.FD) -> bool {
	return probe == nil || probe(ctx, point, fd)
}

// The open file and its name still show exactly what was sampled.
@(private)
unchanged :: proc(fd: posix.FD, path: cstring, sampled: Seen_File) -> bool {
	held, named: posix.stat_t
	return posix.fstat(fd, &held) == .OK && posix.lstat(path, &named) == .OK &&
		seen_of(held) == sampled && seen_of(named) == sampled
}

// A regular file of at most limit bytes, not reached through a final link, read
// whole: a short, grown or replaced file is refused. Missing means only that the
// name did not exist when it was opened. The bytes belong to `a`.
@(private)
read_bounded :: proc(
	path: string, limit: int, a: mem.Allocator, probe: File_Probe = nil, probe_ctx: rawptr = nil,
) -> (data: []u8, found: Look) {
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return nil, .Refused}
	fd := posix.open(cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, .Missing if posix.errno() == .ENOENT else .Refused}
	closed := false
	defer if !closed {posix.close(fd)}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return nil, .Refused}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode & MODE_TYPE != MODE_REGULAR || st.st_size < 0 || i64(st.st_size) > i64(limit) {return nil, .Refused}
	// One spare byte shows a file that grew while it was read.
	out, err := make([]u8, int(st.st_size) + 1, a)
	if err != nil {return nil, .Refused}
	if !passes(probe, probe_ctx, .Sampled, fd) {return nil, .Refused}
	n := 0
	for n < len(out) {
		left := len(out) - n
		got := posix.read(fd, raw_data(out[n:]), uint(left))
		if got == 0 {break}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return nil, .Refused
		}
		n += int(got)
	}
	if n != int(st.st_size) || !unchanged(fd, cpath, seen_of(st)) {return nil, .Refused}
	closed = true
	if posix.close(fd) != .OK {return nil, .Refused}
	return out[:n], .Found
}

// One write call: the count, and the error when the count is negative. Host.write
// replaces it in the check driver and the tests; nil is write(2).
Write_Once :: #type proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (n: int, err: posix.Errno)

@(private)
write_once :: proc(_: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	n := posix.write(fd, raw_data(data), uint(len(data)))
	return int(n), posix.errno() if n < 0 else .NONE
}

// Writes all of data. The limits of a control are checked before the first
// write and before every retry, so an interrupted or short write cannot outlast
// them. Only EINTR is retried.
@(private)
write_fully :: proc(fd: posix.FD, data: []u8, c: ^Copy_Control) -> Copy_Result {
	write, ctx := write_once, rawptr(nil)
	if c != nil && c.write != nil {write, ctx = c.write, c.write_ctx}
	done := 0
	for done < len(data) {
		if c != nil {
			if q := copy_allowed(c); q != .Done {return q}
		}
		n, err := write(ctx, fd, data[done:])
		if n < 0 {
			if err == .EINTR {continue}
			return .Failed
		}
		if n == 0 || n > len(data) - done {return .Failed}
		done += n
	}
	return .Done
}

@(private)
remove_file :: proc(path: string) {
	buf: [2100]u8
	if cpath, ok := c_name(buf[:], path); ok {posix.unlink(cpath)}
}

// Removes a private index of this ticket: after its own attempt claimed the
// name, or, for the one a killed attempt left, only after the reflog showed the
// ticket's own commit in the admitted repository: the name carries the ticket's
// token, so no other ticket writes it. lock is the name git locks while it writes that index. It is taken here without waiting
// and held until the file is gone, so no git writer can put a replacement in
// place between the look and the removal. A lock that exists means a writer may
// still be at work, or someone else made it; both files then stay, and so does
// anything that is not a plain file of ours.
@(private)
remove_stale_private :: proc(private, lock: string, probe: File_Probe = nil, probe_ctx: rawptr = nil) {
	// lifetime: held borrows lock until the release below.
	held, taken := index_lock_take("", lock)
	if !taken {return}
	defer index_lock_release(&held)
	_ = clear_claimed(private, &held, probe, probe_ctx)
}

// Removes the file at a scratch name while claim is held: only a plain file of
// ours, only the one that was looked at, and only while the claim is still ours.
// True when the name is free. Anything uncertain stays.
@(private)
clear_claimed :: proc(private: string, claim: ^Index_Lock, probe: File_Probe = nil, probe_ctx: rawptr = nil) -> bool {
	buf: [2100]u8
	cpath, ok := c_name(buf[:], private)
	if !ok {return false}
	found, again: posix.stat_t
	if posix.lstat(cpath, &found) != .OK {return posix.errno() == .ENOENT && index_lock_owned(claim)}
	if !plain_own_file(found) {return false}
	if !passes(probe, probe_ctx, .Stale, claim.fd) {return false}
	if posix.lstat(cpath, &again) != .OK || !plain_own_file(again) ||
	   again.st_dev != found.st_dev || again.st_ino != found.st_ino {
		return false
	}
	// Last: a lock that is no longer ours excludes nobody.
	return index_lock_owned(claim) && posix.unlink(cpath) == .OK
}

// The name still refers to the file with this identity.
@(private)
names_file :: proc(path: cstring, dev, ino: u64) -> bool {
	st: posix.stat_t
	if posix.lstat(path, &st) != .OK {return false}
	seen := seen_of(st)
	return seen.dev == dev && seen.ino == ino
}

@(private)
plain_own_file :: proc(st: posix.stat_t) -> bool {
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return mode & MODE_TYPE == MODE_REGULAR && st.st_nlink == 1 && st.st_uid == posix.geteuid()
}

// A new private file with the given bytes. A file of the same name left by the
// same token is removed first; the exclusive create then refuses any other.
@(private)
write_private :: proc(path: string, data: []u8) -> bool {
	remove_file(path)
	buf: [2100]u8
	cpath, ok := c_name(buf[:], path)
	if !ok {return false}
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	good := write_fully(fd, data, nil) == .Done
	if posix.close(fd) != .OK {good = false}
	if !good {remove_file(path)}
	return good
}

// Appends the size bytes of source, from its current offset, to target. Fewer or
// more bytes than that are a changed source; no byte past size is written.
@(private)
copy_fd :: proc(source, target: posix.FD, size: i64, c: ^Copy_Control) -> Copy_Result {
	chunk: [32768]u8
	done: i64
	for {
		if q := copy_allowed(c); q != .Done {return q}
		// One byte past the extent shows growth.
		want := min(i64(len(chunk)), size - done + 1)
		got := posix.read(source, raw_data(chunk[:]), uint(want))
		if got == 0 {return .Done if done == size else .Changed}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return .Failed
		}
		if i64(got) > size - done {return .Changed}
		if w := write_fully(target, chunk[:got], c); w != .Done {return w}
		done += i64(got)
		if !passes(c.probe, c.probe_ctx, .Chunk, target) {return .Failed}
	}
}

// An open regular file and what it showed when it was opened.
@(private)
Snapshot :: struct {
	fd:     posix.FD,
	st:     posix.stat_t,
	source: string, // lifetime: borrowed until snapshot_close
}

// missing is true only for ENOENT at the open. On false nothing is open.
@(private)
snapshot_open :: proc(path: string) -> (s: Snapshot, ok, missing: bool) {
	buf: [2100]u8
	cpath, named := c_name(buf[:], path)
	if !named {return {}, false, false}
	fd := posix.open(cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, false, posix.errno() == .ENOENT}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(transmute(posix._mode_t)st.st_mode) & MODE_TYPE != MODE_REGULAR ||
	   st.st_size < 0 {
		posix.close(fd)
		return {}, false, false
	}
	return {fd = fd, st = st, source = path}, true, false
}

// Copies the sampled extent into target, then requires the descriptor and the
// name to show what was sampled. Closes the source; a failed close is Failed.
@(private)
snapshot_copy :: proc(s: ^Snapshot, target: posix.FD, c: ^Copy_Control) -> Copy_Result {
	buf: [2100]u8
	cpath, named := c_name(buf[:], s.source)
	result := Copy_Result.Failed
	if named && passes(c.probe, c.probe_ctx, .Sampled, s.fd) {
		result = copy_fd(s.fd, target, i64(s.st.st_size), c)
		if result == .Done && !unchanged(s.fd, cpath, seen_of(s.st)) {result = .Changed}
	}
	if posix.close(s.fd) != .OK && result == .Done {result = .Failed}
	s.fd = -1
	return result
}

// Copies the index into a new private file under the caller's claim on its name.
// A missing index counts as an empty one, which git spells as a missing file.
// The copy keeps the modification time: git takes the time of an index as the
// point from which its entries are racily clean, and a later time would let it
// trust a changed file by its stat data. Done means that the claim was still
// ours and the name still showed the file written here. Without both, nothing
// is removed.
@(private)
copy_index :: proc(from, to: string, claim: ^Index_Lock, c: ^Copy_Control) -> Copy_Result {
	target_buf: [2100]u8
	target_path, named := c_name(target_buf[:], to)
	if !named {return .Failed}
	// What a killed attempt left.
	if !clear_claimed(to, claim) {return .Contested}
	source, opened, missing := snapshot_open(from)
	if !opened {
		if !missing {return .Failed}
		// The successor of no index is no file, so the name has to be absent.
		st: posix.stat_t
		absent := posix.lstat(target_path, &st) != .OK && posix.errno() == .ENOENT
		return .Done if absent && index_lock_owned(claim) else .Contested
	}
	target := posix.open(target_path, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if target < 0 {
		posix.close(source.fd)
		return .Failed
	}
	// The identity of the new file, taken before anything else can happen. A file
	// that cannot be identified stays.
	made: posix.stat_t
	if posix.fstat(target, &made) != .OK {
		posix.close(source.fd)
		posix.close(target)
		return .Failed
	}
	created := seen_of(made)
	result := snapshot_copy(&source, target, c)
	times := [2]posix.timespec{{tv_nsec = posix.UTIME_OMIT}, source.st.st_mtim}
	if result == .Done && posix.futimens(target, &times) != .OK {result = .Failed}
	if posix.close(target) != .OK && result == .Done {result = .Failed}
	// Both identities, immediately before the copy is accepted or removed.
	ours := names_file(target_path, created.dev, created.ino) && index_lock_owned(claim)
	if result == .Done {return .Done if ours else .Contested}
	if ours {posix.unlink(target_path)}
	return result
}

// A private copy of the index under the name git edits next. The name is claimed
// by taking the lock git itself takes for it, without waiting: a lock that
// exists means another writer, so both names stay as they are and the result is
// Contested. The claim is given up before return, so git can take its lock.
// Whoever got Done cleans up with remove_stale_private, which claims again.
@(private)
claim_copy_index :: proc(from, to, lock: string, c: ^Copy_Control) -> Copy_Result {
	// lifetime: held borrows lock until the release below.
	held, taken := index_lock_take("", lock)
	if !taken {return .Contested}
	defer index_lock_release(&held)
	return copy_index(from, to, &held, c)
}

// The real index held by git's own lock file, so no git writer can change it
// between a comparison and the install of its successor. lock and index are
// borrowed until the release.
@(private)
Index_Lock :: struct {
	fd:          posix.FD, // the lock file, -1 once closed
	dev, ino:    u64,
	held:        bool, // the lock name is ours to remove
	lock, index: string,
}

// Creates the lock file exclusively. False when it exists or cannot be made. A
// lock of another writer is never touched. Without the identity of the new file
// nothing shows that the name is still ours, so it stays.
@(private)
index_lock_take :: proc(index, lock: string) -> (l: Index_Lock, ok: bool) {
	buf: [2100]u8
	cpath := c_name(buf[:], lock) or_return
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		posix.close(fd)
		return
	}
	seen := seen_of(st)
	return {fd = fd, dev = seen.dev, ino = seen.ino, held = true, lock = lock, index = index}, true
}

// The lock git takes before it writes a ref or HEAD, as an Index_Lock that
// installs nothing. A packed ref can have no directory for its loose form, so
// the ones below common_dir are made. One attempt; a lock that exists refuses.
@(private)
ref_lock_take :: proc(common_dir, lock: string) -> (l: Index_Lock, ok: bool) {
	for i in len(common_dir) + 1 ..< len(lock) {
		if lock[i] != '/' {continue}
		buf: [2100]u8
		dir := c_name(buf[:], lock[:i]) or_return
		every := posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
		if posix.mkdir(dir, every) != .OK && posix.errno() != .EEXIST {return}
	}
	return index_lock_take("", lock)
}

// The lock name still refers to the file this process created.
@(private)
index_lock_owned :: proc(l: ^Index_Lock) -> bool {
	if !l.held {return false}
	buf: [2100]u8
	cpath, ok := c_name(buf[:], l.lock)
	return ok && names_file(cpath, l.dev, l.ino)
}

// Writes the successor into the lock file and renames it over the index, which
// keeps its permission bits; a new index gets the bits git gave the successor.
// The lock stays private until the content is complete. On false the index is
// unchanged.
@(private)
index_lock_install :: proc(l: ^Index_Lock, successor: string, c: ^Copy_Control) -> bool {
	if l.fd < 0 || !index_lock_owned(l) {return false}
	lock_buf, index_buf: [2100]u8
	lock_path, ok1 := c_name(lock_buf[:], l.lock)
	index_path, ok2 := c_name(index_buf[:], l.index)
	if !ok1 || !ok2 {return false}
	source, opened, _ := snapshot_open(successor)
	if !opened {return false}
	// snapshot_copy closes the source and reports a failed close.
	if snapshot_copy(&source, l.fd, c) != .Done {return false}
	bits: posix._mode_t
	st: posix.stat_t
	if !passes(c.probe, c.probe_ctx, .Metadata, l.fd) {return false}
	if posix.lstat(index_path, &st) == .OK {
		bits = transmute(posix._mode_t)st.st_mode & 0o777
	} else if posix.errno() == .ENOENT {
		bits = transmute(posix._mode_t)source.st.st_mode & 0o644
	} else {
		return false
	}
	if !passes(c.probe, c.probe_ctx, .Chmod, l.fd) || posix.fchmod(l.fd, transmute(posix.mode_t)bits) != .OK {
		return false
	}
	if posix.fsync(l.fd) != .OK {return false}
	closed := posix.close(l.fd)
	l.fd = -1
	if closed != .OK || !index_lock_owned(l) {return false}
	if posix.renameat(posix.AT_FDCWD, lock_path, posix.AT_FDCWD, index_path) != .OK {return false}
	l.held = false
	return true
}

// Removes the lock if it is still ours. Safe after an install, and on the zero
// value that a failed take returns: its fd 0 was never opened here.
@(private)
index_lock_release :: proc(l: ^Index_Lock) {
	if index_lock_owned(l) {remove_file(l.lock)}
	// held is false after an install, which closed fd itself.
	if l.held && l.fd >= 0 {posix.close(l.fd)}
	l^ = {fd = -1}
}
