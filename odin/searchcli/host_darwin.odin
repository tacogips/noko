#+build darwin
package searchcli

// Darwin IO of one search: componentwise path walks without links, pinned
// directory and image descriptors, shared directory flocks that match the
// store writers' exclusive ones, and the final recheck. The decisions
// themselves live in decide.odin and the stores keep their own codecs.

import "core:sys/posix"
import board "../workboard/store"
import kstore "../knowledge/store"
import kn "../knowledge"
import wb "../workboard"

foreign import sc_libc "system:c"

@(default_calling_convention = "c")
foreign sc_libc {
	@(private, link_name = "__error")
	sc_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	sc_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EWOULDBLOCK :: 35
@(private)
LOCK_SH :: 1
@(private)
LOCK_NB :: 4

// One locked and pinned source: the directory descriptor carries the shared
// lock and fixes the directory identity; the image descriptor fixes the
// committed file so its inode cannot be reused while it is open.
Pinned :: struct {
	used:     bool,
	dir_fd:   i32,
	image_fd: i32,
	dir_dev:  u64,
	dir_ino:  u64,
	img_dev:  u64,
	img_ino:  u64,
	img_size: u64,
}

pinned_none :: proc "contextless" () -> Pinned {
	return Pinned{dir_fd = -1, image_fd = -1}
}

pinned_release :: proc(p: ^Pinned) {
	if p.image_fd >= 0 {posix.close(posix.FD(p.image_fd))}
	if p.dir_fd >= 0 {posix.close(posix.FD(p.dir_fd))} // also drops the flock
	p^ = pinned_none()
}

// Bounded EINTR retries for fstat and fstatat.
@(private)
MAX_STAT_RETRIES :: 16
@(private)
MAX_WRITE_RETRIES :: 64

// Identity and ownership of an open file. ok is false when it cannot be read.
@(private)
File_Ident :: struct {
	dev, ino, size:   u64,
	mode, uid, links: u32,
	ok:               bool,
}

@(private)
fd_ident :: proc(fd: i32) -> (id: File_Ident) {
	for attempt in 0 ..= MAX_STAT_RETRIES {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return}
			return File_Ident{
				dev = u64(u32(st.st_dev)),
				ino = u64(st.st_ino),
				size = u64(st.st_size),
				mode = u32(transmute(posix._mode_t)st.st_mode),
				uid = u32(st.st_uid),
				links = u32(st.st_nlink),
				ok = true,
			}
		}
		if sc_errno()^ != EINTR || attempt == MAX_STAT_RETRIES {return}
	}
	return
}

// The named entry of dir without following links. found is false only on ENOENT.
@(private)
named_ident :: proc(dir: i32, name: cstring) -> (dev, ino, size: u64, found: bool, ok: bool) {
	for attempt in 0 ..= MAX_STAT_RETRIES {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if st.st_size < 0 {return 0, 0, 0, true, false}
			return u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_size), true, true
		}
		err := sc_errno()^
		if err == ENOENT {return 0, 0, 0, false, true}
		if err != EINTR || attempt == MAX_STAT_RETRIES {return 0, 0, 0, false, false}
	}
	return 0, 0, 0, false, false
}

// Walk path one component at a time: no symlink is followed, ".." is refused,
// empty and "." components are skipped. A relative path starts at the working
// directory. Returns an owned descriptor of the final directory.
walk_dir :: proc(path: string) -> (fd: i32, f: Failure) {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {return -1, .Usage}
	cur: i32
	start := 0
	if path[0] == '/' {
		cur = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
		start = 1
	} else {
		cur = i32(posix.open(".", {.DIRECTORY, .CLOEXEC}))
	}
	if cur < 0 {return -1, .Inaccessible}
	at := start
	for at <= len(path) {
		end := at
		for end < len(path) && path[end] != '/' {end += 1}
		part := path[at:end]
		at = end + 1
		if len(part) == 0 || part == "." {continue}
		if part == ".." {
			posix.close(posix.FD(cur))
			return -1, .Inaccessible
		}
		buf: [MAX_PATH_BYTES + 1]u8
		copy(buf[:], part)
		buf[len(part)] = 0
		next := i32(posix.openat(posix.FD(cur), cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		err := sc_errno()^
		posix.close(posix.FD(cur))
		if next < 0 {
			if err == ENOENT {return -1, .Missing}
			return -1, .Inaccessible
		}
		cur = next
	}
	return cur, .None
}

// Walk, then take a nonblocking shared flock on the directory itself and pin
// the committed image. The directory must be private; the image must exist.
pin_source :: proc(path: string, image_name: cstring) -> (p: Pinned, f: Failure) {
	p = pinned_none()
	fd, wf := walk_dir(path)
	if wf != .None {return pinned_none(), wf}
	p.dir_fd = fd
	dir := fd_ident(fd)
	if !dir.ok || dir.mode != 0o040700 || dir.uid != u32(posix.geteuid()) {
		pinned_release(&p)
		return pinned_none(), .Inaccessible
	}
	p.dir_dev, p.dir_ino = dir.dev, dir.ino
	if sc_flock(fd, LOCK_SH | LOCK_NB) != 0 {
		busy := sc_errno()^ == EWOULDBLOCK
		pinned_release(&p)
		if busy {return pinned_none(), .Busy}
		return pinned_none(), .Source
	}
	_, _, _, found, nok := named_ident(fd, image_name)
	if !nok {
		pinned_release(&p)
		return pinned_none(), .Source
	}
	if !found {
		pinned_release(&p)
		return pinned_none(), .Missing
	}
	img := i32(posix.openat(posix.FD(fd), image_name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if img < 0 {
		pinned_release(&p)
		return pinned_none(), .Inaccessible
	}
	p.image_fd = img
	image := fd_ident(img)
	if !image.ok || image.mode != 0o100600 || image.links != 1 || image.uid != u32(posix.geteuid()) {
		pinned_release(&p)
		return pinned_none(), .Inaccessible
	}
	p.img_dev, p.img_ino, p.img_size = image.dev, image.ino, image.size
	p.used = true
	return p, .None
}

// Recheck of one pinned source under the held lock: the same path still names
// the same directory, and the committed name still names the pinned file.
pinned_unchanged :: proc(p: ^Pinned, path: string, image_name: cstring) -> (path_same, image_same: bool) {
	fd, wf := walk_dir(path)
	if wf == .None {
		dir := fd_ident(fd)
		path_same = dir.ok && dir.dev == p.dir_dev && dir.ino == p.dir_ino
		posix.close(posix.FD(fd))
	}
	dev, ino, size, found, ok := named_ident(p.dir_fd, image_name)
	image_same = ok && found && dev == p.img_dev && ino == p.img_ino && size == p.img_size
	if image_same {
		cur := fd_ident(p.image_fd)
		image_same = cur.ok && cur.dev == p.img_dev && cur.ino == p.img_ino && cur.size == p.img_size && cur.links == 1
	}
	return
}

board_failure :: proc "contextless" (r: wb.Reason) -> Failure {
	#partial switch r {
	case .None: return .None
	case .Busy: return .Busy
	case .Corrupt: return .Corrupt
	case .Unsafe_Path: return .Inaccessible
	case .Out_Of_Memory: return .Allocation
	case .Table_Full, .Overflow: return .Too_Large
	}
	return .Source
}

notes_failure :: proc "contextless" (r: kn.Reason) -> Failure {
	#partial switch r {
	case .None: return .None
	case .Busy: return .Busy
	case .Corrupt, .Object_Missing, .Object_Corrupt, .Object_Conflict: return .Corrupt
	case .Unsafe_Path: return .Inaccessible
	case .Out_Of_Memory: return .Allocation
	case .Too_Large, .Table_Full, .Overflow: return .Too_Large
	case .Stale_Version, .Stale_Revision: return .Stale
	}
	return .Source
}

open_board_store :: proc(p: ^Pinned) -> (s: ^board.Store, f: Failure) {
	st, why := board.open(p.dir_fd)
	if why != .None {return nil, board_failure(why)}
	return st, .None
}

open_notes_store :: proc(p: ^Pinned) -> (s: ^kstore.Store, f: Failure) {
	st, why := kstore.open(p.dir_fd)
	if why != .None {return nil, notes_failure(why)}
	return st, .None
}

// All bytes or false. EPIPE (SIGPIPE is ignored by process_main) fails.
write_all :: proc(fd: i32, data: string) -> bool {
	off := 0
	interrupted := 0
	for off < len(data) {
		rest := len(data) - off
		n := posix.write(posix.FD(fd), raw_data(data[off:]), uint(rest))
		if n < 0 {
			if sc_errno()^ == EINTR && interrupted < MAX_WRITE_RETRIES {
				interrupted += 1
				continue
			}
			return false
		}
		if n == 0 || int(n) > rest {return false}
		off += int(n)
		interrupted = 0
	}
	return true
}
