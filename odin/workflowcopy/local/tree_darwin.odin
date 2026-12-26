#+build darwin
// Reading and comparing one flat private tree through an open directory. Every
// observation lists the directory and checks each entry again.
package workflowcopy_local

import wc ".."
import "core:mem"
import "core:sys/posix"

// A bounded flat tree read from one private directory. Entries borrow names
// held in the same value, so the value is filled and used in place.
@(private)
Tree :: struct {
	entries: [MAX_ENTRIES]wc.Entry,
	names:   [MAX_ENTRIES]Name,
	ids:     [MAX_ENTRIES]Identity,
	count:   int,
}

@(private)
Read_Result :: enum u8 {Ok, Unsafe, Out_Of_Memory}

@(private)
release_tree :: proc(t: ^Tree, a: mem.Allocator) {
	for i in 0 ..< t.count {
		if t.entries[i].bytes != nil {delete(t.entries[i].bytes, a)}
	}
	t^ = {}
}

@(private)
list_names :: proc(dir: i32, t: ^Tree) -> bool {
	self, _ := name_of(".")
	// A fresh open file description, so every listing starts at the beginning.
	fd := open_dir_at(dir, &self)
	if fd < 0 {return false}
	stream := posix.fdopendir(posix.FD(fd))
	if stream == nil {
		close_fd(fd)
		return false
	}
	count, read := read_names(stream, t)
	released := close_stream(stream)
	if !read || !released {return false}
	t.count = count
	return true
}

// Sorted names of the open stream, without the dot entries.
@(private)
read_names :: proc(stream: posix.DIR, t: ^Tree) -> (count: int, ok: bool) {
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {return count, posix.errno() == .NONE}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if count == MAX_ENTRIES {return count, false}
		n, named := name_of(leaf)
		if !named {return count, false}
		// Insertion keeps the names sorted by bytes.
		at := count
		for at > 0 && text(&t.names[at - 1]) > leaf {
			t.names[at] = t.names[at - 1]
			at -= 1
		}
		t.names[at] = n
		count += 1
	}
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> (int, bool) {
	done := 0
	for done < len(dst) {
		want: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), uint(want))
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			return done, false
		}
		if n == 0 {break}
		done += int(n)
	}
	return done, true
}

// Fills dst exactly. A short or failed read is false.
@(private)
read_whole :: proc(fd: i32, dst: []u8) -> bool {
	got, ok := read_exact(fd, dst)
	// A consumer build shortens the count of a full read, so the test below decides.
	if ok && len(dst) > 0 && got == len(dst) && faulted(.Short_Read) {got = len(dst) - 1}
	return ok && got == len(dst)
}

// True only when the file ends here. A probe that fails is not an end.
@(private)
at_end :: proc(fd: i32) -> bool {
	extra: [1]u8
	got, ok := read_exact(fd, extra[:])
	if faulted(.Growth) {got = 1}
	if faulted(.Probe) {ok = false}
	return ok && got == 0
}

// A listed entry: an owned directory, or an owned single link private file.
@(private)
listed_entry :: proc(dir: i32, n: ^Name) -> (m: Meta, directory, ok: bool) {
	meta, found, named := named_meta(dir, n)
	if !found || !named || meta.uid != u64(posix.geteuid()) {return {}, false, false}
	if is_dir(meta) {return meta, true, true}
	mode := meta.mode & 0o7777
	if !is_file(meta) || meta.links != 1 || (mode != 0o600 && mode != 0o700) || meta.size < 0 || meta.size > wc.MAX_DEFINITION_BYTES {
		return {}, false, false
	}
	return meta, false, true
}

// An owned descriptor of the listed file, or -1 unless it is still that file, at that
// size and without an ACL.
@(private)
open_listed :: proc(dir: i32, n: ^Name, m: Meta) -> i32 {
	fd := i32(posix.openat(posix.FD(dir), cstr(n), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1}
	opened, ok := fd_meta(fd)
	if !ok || opened.id != m.id || opened.size != m.size || !no_acl(fd) {
		close_fd(fd)
		return -1
	}
	return fd
}

// The exact bytes, owned by the caller with `a`.
@(private)
read_file :: proc(dir: i32, n: ^Name, m: Meta, a: mem.Allocator) -> ([]u8, Read_Result) {
	fd := open_listed(dir, n, m)
	if fd < 0 {return nil, .Unsafe}
	out, result := read_open(fd, int(m.size), a)
	released := close_checked(fd, .Read_Close)
	if result == .Ok && !released {
		delete(out, a)
		return nil, .Unsafe
	}
	return out, result
}

// Exactly size bytes and then the end. The caller owns the result, nil unless Ok.
@(private)
read_open :: proc(fd: i32, size: int, a: mem.Allocator) -> ([]u8, Read_Result) {
	out, err := make([]u8, size, a)
	if err != nil {return nil, .Out_Of_Memory}
	if !read_whole(fd, out) || !at_end(fd) {
		delete(out, a)
		return nil, .Unsafe
	}
	return out, .Ok
}

// The listed file holds exactly want, read in pieces of the buffer.
@(private)
file_holds :: proc(dir: i32, n: ^Name, m: Meta, want, chunk: []u8) -> bool {
	if m.size != i64(len(want)) {return false}
	fd := open_listed(dir, n, m)
	if fd < 0 {return false}
	same := open_holds(fd, want, chunk)
	released := close_checked(fd, .Read_Close)
	return same && released
}

@(private)
open_holds :: proc(fd: i32, want, chunk: []u8) -> bool {
	for at := 0; at < len(want); {
		piece := chunk[:min(len(chunk), len(want) - at)]
		if !read_whole(fd, piece) || string(piece) != string(want[at:at + len(piece)]) {return false}
		at += len(piece)
	}
	return at_end(fd)
}

// Every entry must be an owned single link private file or a directory.
@(private)
read_tree :: proc(dir: i32, t: ^Tree, a: mem.Allocator) -> Read_Result {
	if !list_names(dir, t) {return .Unsafe}
	listed := t.count
	t.count = 0
	for i in 0 ..< listed {
		m, directory, ok := listed_entry(dir, &t.names[i])
		if !ok {return .Unsafe}
		entry := wc.Entry{path = text(&t.names[i])}
		if directory {
			entry.kind = .Directory
		} else {
			bytes, result := read_file(dir, &t.names[i], m, a)
			if result != .Ok {return result}
			entry.kind = .File
			entry.executable = m.mode & 0o7777 == 0o700
			entry.bytes = bytes
		}
		t.entries[i] = entry
		t.ids[i] = m.id
		t.count = i + 1
	}
	return .Ok
}

// The tree in an already open directory equals the sorted want byte for byte. It is
// observed anew and compared in place: only the buffer is allocated.
@(private)
holds :: proc(dir: i32, want: []wc.Entry, a: mem.Allocator) -> bool {
	listing: Tree
	if !list_names(dir, &listing) || listing.count != len(want) {return false}
	chunk, err := make([]u8, COMPARE_CHUNK, a)
	if err != nil {return false}
	defer delete(chunk, a)
	for e, i in want {
		n := &listing.names[i]
		if text(n) != e.path {return false}
		m, directory, ok := listed_entry(dir, n)
		if !ok {return false}
		if directory {
			if e.kind != .Directory || e.executable || len(e.bytes) != 0 {return false}
			continue
		}
		if e.kind != .File || e.executable != (m.mode & 0o7777 == 0o700) || !file_holds(dir, n, m, e.bytes, chunk) {return false}
	}
	return true
}
