package voice

// The private inbox. Directories are walked descriptor by descriptor without
// following links. A segment is staged, synced, published without replacement
// and the directory synced. Failures before publication restore the old state.

import "core:strings"
import "core:sys/posix"

@(private)
MAX_INBOX_DEPTH :: 64

@(private)
Inbox_Error :: enum u8 {
	None,
	Invalid,
	Unsafe,
	Write_Failed,
	Collision,
	// The segment is published but a later step failed.
	Published,
}

// Failure injection for tests inside this package.
@(private)
Fault :: enum u8 {
	None,
	Short_Write,
	Sync,
	Publish,
	Directory_Sync,
}

// The points where tests watch, or fail, a system call of one commit.
@(private)
Inbox_Step :: enum u8 {
	Writer_Close, // after the staged writer is closed; name is the stage
	Listing_Open, // before retention lists the inbox
	Entry_Read, // after each readdir; name is nil at the end of the stream
	Entry_Stat, // before the metadata lookup of a matching entry
	Listing_Close, // after the listing stream is closed
}

@(private)
Inbox :: struct {
	path:      string,
	retention: Retention,
	fault:     Fault,
	// Nil outside tests. A result other than NONE fails that step.
	probe:     proc(data: rawptr, step: Inbox_Step, dir: i32, name: cstring) -> posix.Errno,
	data:      rawptr, // lifetime: the test's frame, which outlives the inbox
}

@(private = "file")
probed :: proc(box: ^Inbox, step: Inbox_Step, dir: i32, name: cstring = nil) -> posix.Errno {
	return box.probe != nil ? box.probe(box.data, step, dir, name) : .NONE
}

@(private)
Created :: struct {
	parent: i32,
	name:   Path,
}

@(private)
Walk :: struct {
	created: [MAX_INBOX_DEPTH]Created,
	count:   int,
}

// Removes the directories this walk created, deepest first, when empty.
@(private)
walk_release :: proc(w: ^Walk, rollback: bool) {
	for i := w.count - 1; i >= 0; i -= 1 {
		e := &w.created[i]
		if rollback {_ = c_unlinkat(e.parent, path_c(&e.name), AT_REMOVEDIR)}
		_ = c_close(e.parent)
	}
	w.count = 0
}

@(private)
walk_open :: proc(path: string, w: ^Walk) -> i32 {
	absolute: Path
	if len(path) == 0 {return -1}
	if path[0] == '/' {
		if !path_set(&absolute, path) {return -1}
	} else {
		cwd: Path
		if !path_resolve(".", &cwd) || !path_set(&absolute, path_string(&cwd), "/", path) {return -1}
	}
	fd := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {return -1}
	rest := path_string(&absolute)
	depth := 0
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		depth += 1
		name: Path
		if part == ".." || len(part) > 255 || depth > MAX_INBOX_DEPTH || !path_set(&name, part) {
			_ = c_close(fd)
			return -1
		}
		// An existing directory, even on a read only parent, is opened below.
		made := c_mkdirat(fd, path_c(&name), 0o700) == 0
		if made {
			parent := i32(posix.dup(posix.FD(fd)))
			if parent < 0 {
				_ = c_unlinkat(fd, path_c(&name), AT_REMOVEDIR)
				_ = c_close(fd)
				return -1
			}
			w.created[w.count] = Created{parent = parent, name = name}
			w.count += 1
		}
		next := i32(posix.openat(posix.FD(fd), path_c(&name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		_ = c_close(fd)
		if next < 0 {return -1}
		fd = next
		if made && c_fchmod(fd, 0o700) != 0 {
			_ = c_close(fd)
			return -1
		}
	}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() ||
	   (transmute(u16)st.st_mode) & 0o077 != 0 {
		_ = c_close(fd)
		return -1
	}
	return fd
}

@(private)
stage_segment :: proc(box: ^Inbox, fd: i32, pcm: []i16) -> bool {
	header := wav_header(len(pcm)) or_return
	write_all(fd, header[:]) or_return
	chunk: [8192]u8
	for at := 0; at < len(pcm); {
		n := min(len(chunk) / 2, len(pcm) - at)
		pcm_bytes(pcm[at:at + n], chunk[:])
		if box.fault == .Short_Write {
			_ = write_all(fd, chunk[:n])
			return false
		}
		write_all(fd, chunk[:2 * n]) or_return
		at += n
	}
	return box.fault != .Sync && c_fsync(fd) == 0
}

// Collects every matching regular file. False unless the stream was read to its
// clean end. The caller owns the names, complete or not.
@(private = "file")
list_segments :: proc(box: ^Inbox, dir: i32, stream: posix.DIR, entries: ^[dynamic]Entry) -> bool {
	for {
		// readdir reports both the end and a failure as nil.
		posix.errno(posix.Errno.NONE)
		item := posix.readdir(stream)
		failure := posix.errno()
		raw := item != nil ? cstring(&item.d_name[0]) : nil
		if injected := probed(box, .Entry_Read, dir, raw); injected != .NONE {
			item, failure = nil, injected
		}
		if item == nil {return failure == .NONE}
		if !segment_name_ok(string(raw)) {continue}
		_ = probed(box, .Entry_Stat, dir, raw)
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), raw, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			if posix.errno() == .ENOENT {continue}
			return false
		}
		if !posix.S_ISREG(st.st_mode) {continue}
		mtime := i128(st.st_mtim.tv_sec) * 1_000_000_000 + i128(st.st_mtim.tv_nsec)
		name, name_err := strings.clone(string(raw))
		if name_err != nil {return false}
		if _, err := append(entries, Entry{name = name, mtime_ns = mtime}); err != nil {
			delete(name)
			return false
		}
	}
}

// Removes what the retention selects, only from a listing that is known to be
// complete and whose stream closed cleanly.
@(private)
prune_inbox :: proc(box: ^Inbox, dir: i32, now_ns: i128) -> bool {
	_ = probed(box, .Listing_Open, dir)
	copy_fd := posix.dup(posix.FD(dir))
	if i32(copy_fd) < 0 {return false}
	stream := posix.fdopendir(copy_fd)
	if stream == nil {
		_ = c_close(i32(copy_fd))
		return false
	}
	posix.rewinddir(stream)
	entries := make([dynamic]Entry)
	defer {
		for e in entries {delete(e.name)}
		delete(entries)
	}
	listed := list_segments(box, dir, stream, &entries)
	closed := posix.closedir(stream) == .OK
	if probed(box, .Listing_Close, dir) != .NONE {closed = false}
	if !listed || !closed {return false}
	prune_select(entries[:], now_ns, box.retention)
	for e in entries {
		if !e.remove {continue}
		name: Path
		if !path_set(&name, e.name) {return false}
		if c_unlinkat(dir, path_c(&name), 0) != 0 && posix.errno() != .ENOENT {return false}
	}
	return true
}

// Publishes one segment under name and prunes. On success final holds the
// canonical absolute path.
@(private)
inbox_commit :: proc(box: ^Inbox, name: string, pcm: []i16, final: ^Path) -> Inbox_Error {
	if box.retention.max_count <= 0 || !segment_name_ok(name) || len(pcm) > MAX_WAV_SAMPLES {return .Invalid}
	leaf: Path
	if !path_set(&leaf, name) {return .Invalid}
	walk: Walk
	dir := walk_open(box.path, &walk)
	if dir < 0 {
		walk_release(&walk, true)
		return .Unsafe
	}
	result := publish_segment(box, dir, &leaf, pcm)
	if result != .None && result != .Published {
		_ = c_close(dir)
		walk_release(&walk, true)
		return result
	}
	defer {
		_ = c_close(dir)
		walk_release(&walk, false)
	}
	if result != .None {return result}
	// Unlimited retention removes nothing, so it lists nothing.
	if !box.retention.unlimited && !prune_inbox(box, dir, i128(epoch_ns())) {return .Published}
	full: Path
	if !path_set(&full, box.path, "/", name) || !path_resolve(path_c(&full), final) {
		return .Published
	}
	return .None
}

// Whether the name still holds the file behind the held metadata.
@(private = "file")
names_stage :: proc(dir: i32, name: ^Path, held: ^posix.stat_t) -> bool {
	now: posix.stat_t
	return posix.fstatat(posix.FD(dir), path_c(name), &now, {.SYMLINK_NOFOLLOW}) == .OK &&
	       now.st_dev == held.st_dev && now.st_ino == held.st_ino
}

@(private)
publish_segment :: proc(box: ^Inbox, dir: i32, leaf: ^Path, pcm: []i16) -> Inbox_Error {
	random: [8]u8
	c_random(raw_data(random[:]), len(random))
	hex := "0123456789abcdef"
	suffix: [16]u8
	for b, i in random {
		suffix[2 * i], suffix[2 * i + 1] = hex[b >> 4], hex[b & 15]
	}
	temp: Path
	if !path_set(&temp, ".voice-tmp-", string(suffix[:])) {return .Invalid}
	fd := i32(posix.openat(posix.FD(dir), path_c(&temp), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Write_Failed}
	held: posix.stat_t
	identified := posix.fstat(posix.FD(fd), &held) == .OK
	ok := identified && c_fchmod(fd, 0o600) == 0 && stage_segment(box, fd, pcm)
	// Closed once, whatever happened. A failed close may have lost bytes.
	closed := c_close(fd) == 0
	if probed(box, .Writer_Close, dir, path_c(&temp)) != .NONE {closed = false}
	// Only the file this call created is published or removed.
	owned := identified && names_stage(dir, &temp, &held)
	if !ok || !closed || !owned || box.fault == .Publish {
		if owned {_ = c_unlinkat(dir, path_c(&temp), 0)}
		return .Write_Failed
	}
	if c_renameatx(dir, path_c(&temp), dir, path_c(leaf), RENAME_EXCL) != 0 {
		collision := posix.errno() == .EEXIST
		if names_stage(dir, &temp, &held) {_ = c_unlinkat(dir, path_c(&temp), 0)}
		return collision ? .Collision : .Write_Failed
	}
	if box.fault == .Directory_Sync || c_fsync(dir) != 0 {return .Published}
	return .None
}
