#+build darwin
// Reading and comparing private trees through directory descriptors.
package workflowcopy_local

import wc ".."
import "core:mem"
import "core:strings"
import "core:sys/posix"

// A bounded flat tree read from one private directory. Entries borrow names
// held in the same value, so the value is filled and used in place.
@(private)
Tree :: struct {
	entries: [MAX_ENTRIES]wc.Entry,
	names:   [MAX_ENTRIES]Name,
	ids:     [MAX_ENTRIES]Identity,
	count:   int,
	overflow: bool,
	nested:  Tree_Index,
}

@(private)
Read_Result :: enum u8 {Ok, Unsafe, Out_Of_Memory}

@(private)
release_tree :: proc(t: ^Tree, a: mem.Allocator) {
	release_index(&t.nested, true, a)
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
		if count == MAX_ENTRIES {t.overflow = true; return count, true}
		n, named := name_of(leaf)
		if !named || !wc.valid_component(leaf) {return count, false}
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
read_whole :: proc(fd: i32, dst: []u8, inject := true) -> bool {
	got, ok := read_exact(fd, dst)
	// A consumer build shortens the count of a full read, so the test below decides.
	if inject && ok && len(dst) > 0 && got == len(dst) && faulted(.Short_Read) {got = len(dst) - 1}
	return ok && got == len(dst)
}

// True only when the file ends here. A probe that fails is not an end.
@(private)
at_end :: proc(fd: i32, inject := true) -> bool {
	extra: [1]u8
	got, ok := read_exact(fd, extra[:])
	if inject && faulted(.Growth) {got = 1}
	if inject && faulted(.Probe) {ok = false}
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
	if !ok || opened != m || !no_acl(fd) {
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
	if result == .Ok && (!released || !still_named(dir, n, m)) {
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
	return same && released && still_named(dir, n, m)
}

@(private)
open_holds :: proc(fd: i32, want, chunk: []u8, inject := true) -> bool {
	for at := 0; at < len(want); {
		piece := chunk[:min(len(chunk), len(want) - at)]
		if !read_whole(fd, piece, inject) || string(piece) != string(want[at:at + len(piece)]) {return false}
		at += len(piece)
	}
	return at_end(fd, inject)
}

// Every entry must be an owned single link private file or a directory.
@(private)
read_tree :: proc(dir: i32, t: ^Tree, forbidden: []Identity, a: mem.Allocator) -> Read_Result {
	if !list_names(dir, t) {t.count = 0; return .Unsafe}
	listed := t.count
	t.count = 0
	root, private := private_dir(dir)
	if !private {return .Unsafe}
	if t.overflow {return read_index(dir, root, &t.nested, forbidden, a)}
	meta: [MAX_ENTRIES]Meta
	for i in 0 ..< listed {
		m, directory, ok := listed_entry(dir, &t.names[i])
		if !ok || m.id.device != root.id.device || is_forbidden(m.id, forbidden) {return .Unsafe}
		if directory {return read_index(dir, root, &t.nested, forbidden, a)}
		meta[i] = m
	}
	budget := wc.MAX_DEFINITION_BYTES - wc.BUNDLE_FRAME_BYTES - len(wc.BUNDLE_MAGIC) - 4
	for i in 0 ..< listed {
		m := meta[i]
		path := text(&t.names[i])
		charge := len(path) + 42 + int(m.size)
		if listed > 1 && charge > budget {return .Unsafe}
		budget -= charge
		bytes, result := read_file(dir, &t.names[i], m, a)
		if result != .Ok {return result}
		t.entries[i] = {path = path, kind = .File, executable = m.mode & 0o7777 == 0o700, bytes = bytes}
		t.ids[i] = m.id
		t.count = i + 1
	}
	if !valid_tree(t.entries[:t.count]) {return .Unsafe}
	return .Ok
}

// The tree in an already open directory equals the sorted want byte for byte. It is
// observed anew and compared in place: only the buffer is allocated.
@(private)
holds :: proc(dir: i32, want: []wc.Entry, ids: []Identity, a: mem.Allocator) -> bool {
	listing: Tree
	if !list_names(dir, &listing) || listing.overflow || listing.count != len(want) {return false}
	chunk, err := make([]u8, COMPARE_CHUNK, a)
	if err != nil {return false}
	defer delete(chunk, a)
	for e, i in want {
		n := &listing.names[i]
		if text(n) != e.path {return false}
		m, directory, ok := listed_entry(dir, n)
		if !ok || directory || m.id != ids[i] {return false}
		if e.kind != .File || e.executable != (m.mode & 0o7777 == 0o700) || !file_holds(dir, n, m, e.bytes, chunk) {return false}
	}
	return true
}

// Expanded indexes pair entries and identities at stable positions. New paths
// and bytes borrow the request. Old paths and bytes are owned until release.
@(private)
Tree_Row :: struct {
	id: Identity,
	parent, base: int,
}
@(private)
Tree_Index :: struct {
	entries: []wc.Entry,
	rows: []Tree_Row,
	count: int,
}

@(private)
release_index :: proc(index: ^Tree_Index, owned: bool, a: mem.Allocator) {
	if owned {
		for e in index.entries[:index.count] {
			if e.bytes != nil {delete(e.bytes, a)}
			delete(e.path, a)
		}
		delete(index.entries, a)
	}
	delete(index.rows, a)
	index^ = {}
}

@(private)
tree_entries :: proc(t: ^Tree) -> []wc.Entry {
	if t.nested.rows != nil {return t.nested.entries[:t.nested.count]}
	return t.entries[:t.count]
}

@(private)
flat_tree :: proc(tree: []wc.Entry) -> bool {
	if len(tree) > MAX_ENTRIES {return false}
	for e in tree {
		if e.kind != .File || wc.basename_offset(e.path) != 0 {return false}
	}
	return true
}

@(private)
valid_tree :: proc(tree: []wc.Entry) -> bool {
	size, ok := wc.tree_body_size(tree)
	return ok && ((len(tree) == 1 && flat_tree(tree) && !tree[0].executable) ||
		size <= wc.MAX_DEFINITION_BYTES - wc.BUNDLE_FRAME_BYTES)
}

@(private)
index_parents :: proc(index: ^Tree_Index) {
	for e, i in index.entries[:index.count] {
		row := &index.rows[i]
		row.base = wc.basename_offset(e.path)
		row.parent = -1
		if row.base == 0 {continue}
		for previous, above in index.entries[:i] {
			if previous.path == e.path[:row.base - 1] {
				row.parent = above
				break
			}
		}
	}
}

@(private)
still_named :: proc(parent: i32, name: ^Name, m: Meta) -> bool {
	named, found, ok := named_meta(parent, name)
	return found && ok && named == m
}

@(private)
open_tree_dir :: proc(parent: i32, name: ^Name, m: Meta) -> i32 {
	if !is_dir(m) || !still_named(parent, name, m) {return -1}
	fd := open_dir_at(parent, name)
	if fd < 0 {return -1}
	opened, valid := private_dir(fd)
	if valid && opened == m {return fd}
	close_fd(fd)
	return -1
}

@(private)
open_listing :: proc(dir: i32) -> posix.DIR {
	dot, _ := name_of(".")
	fd := open_dir_at(dir, &dot)
	if fd < 0 {return nil}
	stream := posix.fdopendir(posix.FD(fd))
	if stream == nil {close_fd(fd)}
	return stream
}

@(private)
Tree_Scan :: struct {
	index: ^Tree_Index,
	root: Identity,
	forbidden: []Identity,
	allocator: mem.Allocator,
	// A single buffer borrowed by the recursive scan. The active prefix
	// belongs to the ancestors, each frame writes only its next component.
	path: [wc.MAX_TREE_PATH]u8,
	budget: int,
	chunk: []u8,
	mode: enum {Read, Compare, Partial},
	seen: int,
	visited: [wc.MAX_TREE_ENTRIES]bool,
}

@(private)
read_index :: proc(dir: i32, root: Meta, index: ^Tree_Index, forbidden: []Identity, a: mem.Allocator) -> Read_Result {
	entries, entry_err := make([]wc.Entry, wc.MAX_TREE_ENTRIES, a)
	if entry_err != nil {return .Out_Of_Memory}
	rows, row_err := make([]Tree_Row, wc.MAX_TREE_ENTRIES, a)
	if row_err != nil {
		delete(entries, a)
		return .Out_Of_Memory
	}
	index^ = {entries = entries, rows = rows}
	scan := Tree_Scan{index = index, root = root.id, allocator = a, forbidden = forbidden,
		budget = wc.MAX_DEFINITION_BYTES - wc.BUNDLE_FRAME_BYTES - len(wc.BUNDLE_MAGIC) - 4}
	if result := scan_dir(&scan, dir, -1, 0, 0); result != .Ok {return result}
	// A depth-first listing is not byte order (a, a.txt, a/x).
	for i in 1 ..< index.count {
		for at := i; at > 0 && entries[at].path < entries[at - 1].path; at -= 1 {
			entries[at], entries[at - 1] = entries[at - 1], entries[at]
			rows[at], rows[at - 1] = rows[at - 1], rows[at]
		}
	}
	if !valid_tree(entries[:index.count]) {return .Unsafe}
	index_parents(index)
	return .Ok
}

@(private)
scan_dir :: proc(scan: ^Tree_Scan, dir: i32, parent, prefix, depth: int) -> Read_Result {
	stream := open_listing(dir)
	if stream == nil {return .Unsafe}
	result := scan_children(scan, stream, dir, parent, prefix, depth)
	released := close_stream(stream)
	return result if released else .Unsafe
}

@(private)
scan_children :: proc(scan: ^Tree_Scan, stream: posix.DIR, dir: i32, parent, prefix, depth: int) -> Read_Result {
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {return .Ok if posix.errno() == .NONE else .Unsafe}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if depth >= wc.MAX_TREE_DEPTH || !wc.valid_component(leaf) {return .Unsafe}
		name, named := name_of(leaf)
		if !named {return .Unsafe}
		m, directory, ok := listed_entry(dir, &name)
		if !ok || m.id.device != scan.root.device || is_forbidden(m.id, scan.forbidden) {return .Unsafe}
		at, end: int
		if scan.mode == .Read {
			result: Read_Result
			at, end, result = capture_entry(scan, dir, &name, m, directory, prefix)
			if result != .Ok {return result}
		} else {
			at = matching_entry(scan.index, parent, leaf)
			if at < 0 || scan.visited[at] || scan.index.rows[at].id != m.id {return .Unsafe}
			scan.visited[at] = true
			e := scan.index.entries[at]
			if directory != (e.kind == .Directory) {return .Unsafe}
			if !directory {
				if scan.mode == .Compare {
					if e.executable != (m.mode & 0o7777 == 0o700) || !file_holds(dir, &name, m, e.bytes, scan.chunk) {return .Unsafe}
				} else {
					fd := open_listed(dir, &name, m)
					if fd < 0 {return .Unsafe}
					if !close_checked(fd, .Read_Close) || !still_named(dir, &name, m) {return .Unsafe}
				}
			}
			scan.seen += 1
		}
		if directory {
			child := open_tree_dir(dir, &name, m)
			if child < 0 {return .Unsafe}
			result := scan_dir(scan, child, at, end, depth + 1)
			released := close_checked(child, .Dir_Close)
			if !released || !still_named(dir, &name, m) {return .Unsafe}
			if result != .Ok {return result}
		}
	}
}

@(private)
matching_entry :: proc(index: ^Tree_Index, parent: int, name: string) -> int {
	for row, i in index.rows[:index.count] {
		if row.parent == parent && index.entries[i].path[row.base:] == name {return i}
	}
	return -1
}

@(private)
capture_entry :: proc(scan: ^Tree_Scan, dir: i32, name: ^Name, m: Meta, directory: bool, prefix: int) -> (int, int, Read_Result) {
	index := scan.index
	at := index.count
	base := prefix
	if prefix != 0 {base += 1}
	end := base + name.n
	if at == len(index.entries) || end > len(scan.path) {return 0, 0, .Unsafe}
	charge := 10 + end
	if directory {
		if m.id == scan.root {return 0, 0, .Unsafe}
		for row in index.rows[:at] {
			if row.id == m.id {return 0, 0, .Unsafe}
		}
	} else {
		charge += 32 + int(m.size)
	}
	if charge > scan.budget {return 0, 0, .Unsafe}
	scan.budget -= charge
	if prefix != 0 {scan.path[prefix] = '/'}
	copy(scan.path[base:end], text(name))
	path, err := strings.clone(string(scan.path[:end]), scan.allocator)
	if err != nil {return 0, 0, .Out_Of_Memory}
	index.entries[at] = {path = path, kind = .Directory}
	index.rows[at].id = m.id
	index.count += 1
	if !directory {
		bytes, result := read_file(dir, name, m, scan.allocator)
		if result != .Ok {return 0, 0, result}
		index.entries[at] = {path = path, kind = .File, executable = m.mode & 0o7777 == 0o700, bytes = bytes}
	}
	return at, end, .Ok
}

@(private)
index_holds :: proc(fd: i32, root: Identity, index: ^Tree_Index, forbidden: []Identity, a: mem.Allocator, partial: bool) -> bool {
	scan := Tree_Scan{index = index, root = root, allocator = a, forbidden = forbidden, mode = .Partial}
	if !partial {
		chunk, err := make([]u8, COMPARE_CHUNK, a)
		if err != nil {return false}
		scan.chunk = chunk
		scan.mode = .Compare
	}
	result := scan_dir(&scan, fd, -1, 0, 0)
	if scan.chunk != nil {delete(scan.chunk, a)}
	want := 0
	for row in index.rows[:index.count] {
		if row.id != (Identity{}) {want += 1}
	}
	return result == .Ok && scan.seen == want && (partial || want == index.count)
}

// Fill and sync each directory in postorder. The index keeps each acquired
// identity before any operation that may fail.
@(private)
fill_index :: proc(dir: i32, root: Identity, index: ^Tree_Index, parent: int) -> bool {
	for &row, i in index.rows[:index.count] {
		if row.parent != parent {continue}
		e := index.entries[i]
		name, _ := name_of(e.path[row.base:])
		if e.kind == .Directory {
			child, id, _ := make_dir(dir, &name)
			row.id = id
			if child < 0 {return false}
			filled := id.device == root.device && fill_index(child, root, index, i)
			released := close_checked(child, .Bundle_Close)
			if !filled || !released || !child_is(dir, &name, id) {return false}
		} else {
			id, written := write_file(dir, &name, e.bytes, e.executable)
			row.id = id
			if !written || id.device != root.device || !child_is(dir, &name, id) {return false}
		}
	}
	return sync_fd(dir)
}

@(private)
empty_index :: proc(dir: i32, index: ^Tree_Index, parent: int) -> bool {
	for &row, i in index.rows[:index.count] {
		if row.parent != parent || row.id == (Identity{}) {continue}
		e := index.entries[i]
		name, _ := name_of(e.path[row.base:])
		m, directory, ok := listed_entry(dir, &name)
		if !ok || m.id != row.id || directory != (e.kind == .Directory) {return false}
		if directory {
			child := open_tree_dir(dir, &name, m)
			if child < 0 {return false}
			emptied := empty_index(child, index, i)
			after, private := private_dir(child)
			released := close_checked(child, .Retire_Close)
			if !emptied || !private || after.id != row.id || !released || !still_named(dir, &name, after) ||
				!remove_empty(dir, &name, row.id) {return false}
		} else {
			fd := open_listed(dir, &name, m)
			if fd < 0 {return false}
			released := close_checked(fd, .Retire_Close)
			if !released || !still_named(dir, &name, m) || posix.unlinkat(posix.FD(dir), cstr(&name), {}) != .OK {return false}
		}
	}
	return sync_fd(dir)
}

@(private)
retire_index :: proc(parent: i32, name: ^Name, id: Identity, index: ^Tree_Index, forbidden: []Identity, a: mem.Allocator, partial: bool) -> bool {
	m, found, named := named_meta(parent, name)
	if !found || !named || m.id != id {return false}
	fd := open_tree_dir(parent, name, m)
	if fd < 0 {return false}
	emptied := index_holds(fd, id, index, forbidden, a, partial) && empty_index(fd, index, -1)
	after, private := private_dir(fd)
	released := close_checked(fd, .Retire_Close)
	return emptied && private && after.id == id && released && still_named(parent, name, after) &&
		remove_empty(parent, name, id) && sync_fd(parent)
}
