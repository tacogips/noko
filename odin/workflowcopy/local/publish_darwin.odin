#+build darwin
// Descriptor publication of one flat private bundle. Every handle and recovery
// helper stays private. The permission, gate and recovery choices come from the
// pure policy. Nothing outside the destination parent is written.
package workflowcopy_local

import wc ".."
import c "core:c"
import "core:mem"
import "core:sys/posix"

foreign import workflowcopy_libc "system:c"

@(default_calling_convention = "c")
foreign workflowcopy_libc {
	@(private, link_name = "renameatx_np")
	copy_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	copy_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np")
	copy_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	copy_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "arc4random_buf")
	copy_random :: proc(buf: rawptr, size: c.size_t) ---
}

@(private)
RENAME_SWAP :: u32(2)
@(private)
RENAME_EXCL :: u32(4)
@(private)
MAX_ENTRIES :: 16
@(private)
MAX_PARENTS :: 32
@(private)
STAGE_PREFIX :: ".noko-copy-"
@(private)
INNER :: "bundle"
MAX_REPORT_PATH :: wc.MAX_PATH_BYTES + 128

Identity :: struct {
	device, inode: u64,
}

// Boundaries at which a host or a test consumer may observe or interrupt.
Point :: enum u8 {Validated, Parents_Created, Staged, Before_Publish, Published, Before_Commit, Committed}

Host :: struct {
	data:    rawptr,
	// The current catalog head of the selected source.
	head:    proc(data: rawptr) -> wc.Evidence,
	// True when the tree is the complete export of a verified revision.
	owned:   proc(data: rawptr, tree: []wc.Entry) -> bool,
	// Optional. False is a failure at that point.
	observe: proc(data: rawptr, point: Point) -> bool,
}

// Every slice and string is borrowed for the publish call.
Request :: struct {
	destination: string,
	tree:        []wc.Entry,
	selected:    wc.Evidence,
	overwrite:   bool,
	// Catalog storage and configuration directories.
	forbidden:   []Identity,
	host:        Host,
}

Status :: enum u8 {
	Published,
	Exists,
	Foreign,
	Stale,
	Invalid_Destination,
	Unsafe_Destination,
	Invalid_Bundle,
	Busy,
	// The destination is as it was before the call.
	Failed,
	Recovery_Required,
	// The destination holds the new bundle. Scratch or reporting is incomplete.
	Committed_Unclean,
	Out_Of_Memory,
}

Report :: struct {
	status:   Status,
	path:     [MAX_REPORT_PATH]u8,
	path_len: int,
}

// The retained recovery location, or an empty string.
retained :: proc(r: ^Report) -> string {
	return string(r.path[:r.path_len])
}

@(private)
Name :: struct {
	buf: [wc.MAX_COMPONENT_BYTES + 1]u8,
	n:   int,
}

@(private)
name_of :: proc(s: string) -> (out: Name, ok: bool) {
	if len(s) == 0 || len(s) > wc.MAX_COMPONENT_BYTES {return {}, false}
	copy(out.buf[:], s)
	out.n = len(s)
	return out, true
}

@(private)
cstr :: proc(n: ^Name) -> cstring {
	return cstring(&n.buf[0])
}

@(private)
text :: proc(n: ^Name) -> string {
	return string(n.buf[:n.n])
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {_ = posix.close(posix.FD(fd))}
}

@(private)
DIR_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

@(private)
open_dir_at :: proc(parent: i32, n: ^Name) -> i32 {
	return i32(posix.openat(posix.FD(parent), cstr(n), DIR_FLAGS))
}

@(private)
Meta :: struct {
	id:                   Identity,
	uid, links, mode:     u64,
	size:                 i64,
}

@(private)
meta_from :: proc(st: posix.stat_t) -> Meta {
	return Meta {
		id = {u64(st.st_dev), u64(st.st_ino)},
		uid = u64(st.st_uid),
		links = u64(st.st_nlink),
		mode = u64(u32(transmute(posix._mode_t)st.st_mode)),
		size = i64(st.st_size),
	}
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return meta_from(st), true
}

// found false with ok true means the name does not exist.
@(private)
named_meta :: proc(dir: i32, n: ^Name) -> (m: Meta, found, ok: bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), cstr(n), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, false, posix.errno() == .ENOENT
	}
	return meta_from(st), true, true
}

@(private)
is_dir :: proc(m: Meta) -> bool {return m.mode & 0o170000 == 0o040000}
@(private)
is_file :: proc(m: Meta) -> bool {return m.mode & 0o170000 == 0o100000}

@(private)
no_acl :: proc(fd: i32) -> bool {
	acl := copy_acl_get_fd(fd, 0x100)
	if acl != nil {
		_ = copy_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

// The kernel spelling of the descriptor equals the requested path, so a case or
// normalization alias is refused.
@(private)
spelled :: proc(fd: i32, want: string) -> bool {
	path: [4096]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	return string(path[:n]) == want
}

// Whether fd is a directory only the caller can change the names of: owned by
// the caller, not writable by group or others, and without any ACL. Any ACL is
// refused, a deny-only one too, since its entries are not read.
held_by_caller :: proc(fd: i32) -> bool {
	m, ok := fd_meta(fd)
	return ok && is_dir(m) && m.mode & 0o022 == 0 && m.uid == u64(posix.geteuid()) && no_acl(fd)
}

@(private)
private_dir :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || !is_dir(m) || m.mode & 0o7777 != 0o700 || m.uid != u64(posix.geteuid()) || !no_acl(fd) {
		return {}, false
	}
	return m, true
}

@(private)
is_forbidden :: proc(id: Identity, forbidden: []Identity) -> bool {
	for f in forbidden {
		if f == id {return true}
	}
	return false
}

// An ancestor belongs to root or to the caller and is never writable by others.
// Group write is allowed only where the caller owns the directory, as at the
// root of a user's external volume. The final parent is always 0700.
@(private)
safe_ancestor :: proc(m: Meta) -> bool {
	if !is_dir(m) {return false}
	if m.uid == u64(posix.geteuid()) {return m.mode & 0o002 == 0}
	return m.uid == 0 && m.mode & 0o022 == 0
}

// Open the deepest existing ancestor of path. existing is its prefix length.
@(private)
walk :: proc(path: string, forbidden: []Identity) -> (fd: i32, existing: int, ok: bool) {
	current := i32(posix.open("/", DIR_FLAGS))
	if current < 0 {return -1, 0, false}
	keep := false
	defer if !keep {close_fd(current)}
	existing = 1
	start := 1
	for start < len(path) {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		part, valid := name_of(path[start:end])
		if !valid {return -1, 0, false}
		child := open_dir_at(current, &part)
		if child < 0 {
			if posix.errno() == .ENOENT {break}
			return -1, 0, false
		}
		m, got := fd_meta(child)
		if !got || !safe_ancestor(m) || is_forbidden(m.id, forbidden) || !spelled(child, path[:end]) {
			close_fd(child)
			return -1, 0, false
		}
		close_fd(current)
		current = child
		existing = end
		start = end + 1
	}
	keep = true
	return current, existing, true
}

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
	defer _ = posix.closedir(stream)
	count := 0
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {
			if posix.errno() != .NONE {return false}
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if count == MAX_ENTRIES {return false}
		n, ok := name_of(leaf)
		if !ok {return false}
		// Insertion keeps the names sorted by bytes.
		at := count
		for at > 0 && text(&t.names[at - 1]) > leaf {
			t.names[at] = t.names[at - 1]
			at -= 1
		}
		t.names[at] = n
		count += 1
	}
	t.count = count
	return true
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

@(private)
read_file :: proc(dir: i32, n: ^Name, m: Meta, a: mem.Allocator) -> ([]u8, Read_Result) {
	fd := i32(posix.openat(posix.FD(dir), cstr(n), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, .Unsafe}
	defer close_fd(fd)
	opened, ok := fd_meta(fd)
	if !ok || opened.id != m.id || opened.size != m.size || !no_acl(fd) {return nil, .Unsafe}
	size := int(m.size)
	// One extra byte detects growth while reading.
	buf, err := make([]u8, size + 1, a)
	if err != nil {return nil, .Out_Of_Memory}
	defer delete(buf, a)
	got, read_ok := read_exact(fd, buf)
	if !read_ok || got != size {return nil, .Unsafe}
	out, out_err := make([]u8, size, a)
	if out_err != nil {return nil, .Out_Of_Memory}
	copy(out, buf[:size])
	return out, .Ok
}

// Every entry must be an owned single link private file or a directory.
@(private)
read_tree :: proc(dir: i32, t: ^Tree, a: mem.Allocator) -> Read_Result {
	if !list_names(dir, t) {return .Unsafe}
	listed := t.count
	t.count = 0
	for i in 0 ..< listed {
		m, found, ok := named_meta(dir, &t.names[i])
		if !found || !ok || m.uid != u64(posix.geteuid()) {return .Unsafe}
		entry := wc.Entry{path = text(&t.names[i])}
		if is_dir(m) {
			entry.kind = .Directory
		} else {
			mode := m.mode & 0o7777
			if !is_file(m) || m.links != 1 || (mode != 0o600 && mode != 0o700) || m.size < 0 || m.size > wc.MAX_DEFINITION_BYTES {
				return .Unsafe
			}
			bytes, result := read_file(dir, &t.names[i], m, a)
			if result != .Ok {return result}
			entry.kind = .File
			entry.executable = mode == 0o700
			entry.bytes = bytes
		}
		t.entries[i] = entry
		t.ids[i] = m.id
		t.count = i + 1
	}
	return .Ok
}

// The tree in an already open directory equals want byte for byte.
@(private)
holds :: proc(dir: i32, want: []wc.Entry, a: mem.Allocator) -> bool {
	t := new(Tree, a)
	if t == nil {return false}
	defer free(t, a)
	defer release_tree(t, a)
	return read_tree(dir, t, a) == .Ok && wc.same_tree(t.entries[:t.count], want)
}

// The named child is exactly this directory and holds exactly this tree.
@(private)
child_holds :: proc(parent: i32, n: ^Name, id: Identity, want: []wc.Entry, a: mem.Allocator) -> bool {
	fd := open_dir_at(parent, n)
	if fd < 0 {return false}
	defer close_fd(fd)
	m, ok := private_dir(fd)
	return ok && m.id == id && holds(fd, want, a)
}

@(private)
child_is :: proc(parent: i32, n: ^Name, id: Identity) -> bool {
	m, found, ok := named_meta(parent, n)
	return found && ok && m.id == id
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK
}

@(private)
make_dir :: proc(parent: i32, n: ^Name) -> (fd: i32, id: Identity, made: bool) {
	if posix.mkdirat(posix.FD(parent), cstr(n), transmute(posix.mode_t)u16(0o700)) != .OK {return -1, {}, false}
	fd = open_dir_at(parent, n)
	if fd < 0 {return -1, {}, true}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) != .OK {
		close_fd(fd)
		return -1, {}, true
	}
	m, ok := private_dir(fd)
	if !ok {
		close_fd(fd)
		return -1, {}, true
	}
	return fd, m.id, true
}

@(private)
write_file :: proc(dir: i32, n: ^Name, bytes: []u8, executable: bool) -> (Identity, bool) {
	mode: u16 = executable ? 0o700 : 0o600
	fd := i32(posix.openat(posix.FD(dir), cstr(n), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)mode))
	if fd < 0 {return {}, false}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok {return {}, false}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) != .OK {return m.id, false}
	done := 0
	for done < len(bytes) {
		want: int = len(bytes) - done
		count := posix.write(posix.FD(fd), raw_data(bytes[done:]), uint(want))
		if count < 0 && posix.errno() == .EINTR {continue}
		if count <= 0 {return m.id, false}
		done += int(count)
	}
	return m.id, sync_fd(fd)
}

// Remove only the files this run can name by identity, then the empty directory.
// An unexpected entry stops the removal and keeps the directory.
@(private)
retire :: proc(stage: i32, inner: ^Name, id: Identity, names: []Name, ids: []Identity) -> bool {
	fd := open_dir_at(stage, inner)
	if fd < 0 {return false}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok || m.id != id {return false}
	listing: Tree
	if !list_names(fd, &listing) || listing.count > len(names) {return false}
	for i in 0 ..< listing.count {
		known := false
		for &n, j in names {
			if text(&n) == text(&listing.names[i]) && child_is(fd, &n, ids[j]) {known = true}
		}
		if !known {return false}
	}
	for &n, j in names {
		if child_is(fd, &n, ids[j]) && posix.unlinkat(posix.FD(fd), cstr(&n), {}) != .OK {return false}
	}
	return posix.unlinkat(posix.FD(stage), cstr(inner), {.REMOVEDIR}) == .OK
}

@(private)
remove_empty :: proc(parent: i32, n: ^Name, id: Identity) -> bool {
	return child_is(parent, n, id) && posix.unlinkat(posix.FD(parent), cstr(n), {.REMOVEDIR}) == .OK
}

@(private)
hex_bytes :: proc(dst: []u8, src: []u8) {
	digits := "0123456789abcdef"
	for b, i in src {
		dst[2 * i] = digits[b >> 4]
		dst[2 * i + 1] = digits[b & 15]
	}
}

// Stage names carry a hash of the leaf, so a later run finds a remnant.
@(private)
stage_prefix :: proc(leaf: string) -> Name {
	hash: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(leaf) {
		hash = (hash ~ u64(leaf[i])) * 0x100000001b3
	}
	raw: [8]u8
	for i in 0 ..< 8 {raw[i] = u8(hash >> uint(56 - 8 * i))}
	out: Name
	out.n = copy(out.buf[:], STAGE_PREFIX)
	hex_bytes(out.buf[out.n:], raw[:])
	out.n += 16
	out.buf[out.n] = '-'
	out.n += 1
	return out
}

@(private)
report_path :: proc(r: ^Report, parent: string, leaf: string) {
	n := copy(r.path[:], parent)
	if parent != "/" {n += copy(r.path[n:], "/")}
	n += copy(r.path[n:], leaf)
	r.path_len = n
}

// found is true when an earlier interrupted run left a stage for this leaf.
@(private)
remnant :: proc(parent: i32, prefix: ^Name) -> (leaf: Name, found, ok: bool) {
	self, _ := name_of(".")
	fd := open_dir_at(parent, &self)
	if fd < 0 {return {}, false, false}
	stream := posix.fdopendir(posix.FD(fd))
	if stream == nil {
		close_fd(fd)
		return {}, false, false
	}
	defer _ = posix.closedir(stream)
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {return {}, false, posix.errno() == .NONE}
		name := string(cstring(rawptr(&item.d_name[0])))
		if len(name) > prefix.n && name[:prefix.n] == text(prefix) {
			leaf, ok = name_of(name)
			return leaf, ok, ok
		}
	}
}

@(private)
lock_dir :: proc(fd: i32) -> bool {
	return copy_flock(fd, 2 | 4) == 0 // exclusive and nonblocking
}

@(private)
observe :: proc(h: Host, p: Point) -> bool {
	return h.observe == nil || h.observe(h.data, p)
}

@(private)
valid_tree :: proc(tree: []wc.Entry) -> bool {
	if len(tree) == 0 || len(tree) > MAX_ENTRIES {return false}
	for e, i in tree {
		if e.kind != .File || e.path == "." || e.path == ".." || len(e.path) == 0 || len(e.path) > wc.MAX_COMPONENT_BYTES {return false}
		for j in 0 ..< len(e.path) {
			if e.path[j] == '/' || e.path[j] == '\\' || e.path[j] == 0 {return false}
		}
		if len(e.bytes) > wc.MAX_DEFINITION_BYTES {return false}
		for other in tree[:i] {
			if fold_equal(other.path, e.path) {return false}
		}
		if i > 0 && tree[i - 1].path >= e.path {return false}
	}
	return true
}

@(private)
fold_equal :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {x += 32}
		if y >= 'A' && y <= 'Z' {y += 32}
		if x != y {return false}
	}
	return true
}

@(private)
Parent :: struct {
	above: i32,
	name:  Name,
	id:    Identity,
}

// Everything one publication holds. Released once on every path.
@(private)
Job :: struct {
	req:        ^Request,
	allocator:  mem.Allocator,
	parent_path, leaf_name: string,
	leaf:       Name,
	parent:     i32,
	parent_id:  Identity,
	made:       [MAX_PARENTS]Parent,
	made_count: int,
	// The walked ancestor, every created parent and the stage.
	held:       [MAX_PARENTS + 2]i32,
	held_count: int,
	target:     wc.Target,
	target_id:  Identity,
	old:        Tree,
	stage_name: Name,
	inner:      Name,
	stage:      i32,
	stage_id:   Identity,
	bundle_id:  Identity,
	new_names:  [MAX_ENTRIES]Name,
	new_ids:    [MAX_ENTRIES]Identity,
}

@(private)
hold :: proc(j: ^Job, fd: i32) {
	j.held[j.held_count] = fd
	j.held_count += 1
}

@(private)
drop_parents :: proc(j: ^Job) -> bool {
	clean := true
	for i := j.made_count - 1; i >= 0; i -= 1 {
		if !remove_empty(j.made[i].above, &j.made[i].name, j.made[i].id) {
			clean = false
			break
		}
	}
	j.made_count = 0
	return clean
}

// Remove the unpublished stage. false keeps it for recovery.
@(private)
drop_stage :: proc(j: ^Job) -> bool {
	if j.stage < 0 {return true}
	n := len(j.req.tree)
	if j.bundle_id != (Identity{}) && !retire(j.stage, &j.inner, j.bundle_id, j.new_names[:n], j.new_ids[:n]) {
		return false
	}
	return remove_empty(j.parent, &j.stage_name, j.stage_id)
}

@(private)
open_parent :: proc(j: ^Job, fd: i32, existing: int) -> (missing, ok: bool) {
	m, private := private_dir(fd)
	if !private {return false, false}
	j.parent, j.parent_id = fd, m.id
	return existing < len(j.parent_path), true
}

@(private)
inspect_target :: proc(j: ^Job) -> Status {
	m, found, ok := named_meta(j.parent, &j.leaf)
	if !ok {return .Unsafe_Destination}
	if !found {
		j.target = .Absent
		return .Published
	}
	if is_forbidden(m.id, j.req.forbidden) {return .Unsafe_Destination}
	j.target_id = m.id
	j.target = .Foreign
	if !is_dir(m) {return .Published}
	fd := open_dir_at(j.parent, &j.leaf)
	if fd < 0 {return .Unsafe_Destination}
	defer close_fd(fd)
	full: [MAX_REPORT_PATH]u8
	n := copy(full[:], j.parent_path)
	if j.parent_path != "/" {n += copy(full[n:], "/")}
	n += copy(full[n:], j.leaf_name)
	if !spelled(fd, string(full[:n])) {return .Unsafe_Destination}
	opened, private := private_dir(fd)
	if !private || opened.id != m.id {return .Published}
	switch read_tree(fd, &j.old, j.allocator) {
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Unsafe:
		return .Published
	case .Ok:
	}
	if j.req.host.owned(j.req.host.data, j.old.entries[:j.old.count]) {j.target = .Owned}
	return .Published
}

@(private)
create_parents :: proc(j: ^Job, existing: int) -> bool {
	path := j.parent_path
	start := existing + 1
	if existing == 1 {start = 1}
	current := j.parent
	for start < len(path) {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		n, ok := name_of(path[start:end])
		if !ok || j.made_count == MAX_PARENTS {return false}
		fd, id, made := make_dir(current, &n)
		if made {
			j.made[j.made_count] = {current, n, id}
			j.made_count += 1
		}
		if fd < 0 {return false}
		hold(j, fd)
		if !sync_fd(current) || !spelled(fd, path[:end]) {return false}
		current = fd
		start = end + 1
	}
	m, ok := private_dir(current)
	if !ok {return false}
	j.parent, j.parent_id = current, m.id
	return true
}

@(private)
build_stage :: proc(j: ^Job) -> bool {
	j.stage_name = stage_prefix(j.leaf_name)
	random: [8]u8
	copy_random(&random[0], len(random))
	hex_bytes(j.stage_name.buf[j.stage_name.n:], random[:])
	j.stage_name.n += 16
	fd, id, made := make_dir(j.parent, &j.stage_name)
	if !made || fd < 0 {return false}
	j.stage, j.stage_id = fd, id
	hold(j, fd)
	bundle, bundle_id, bundle_made := make_dir(j.stage, &j.inner)
	if !bundle_made || bundle < 0 {return false}
	defer close_fd(bundle)
	j.bundle_id = bundle_id
	for e, i in j.req.tree {
		n, ok := name_of(e.path)
		if !ok {return false}
		j.new_names[i] = n
		file_id, written := write_file(bundle, &j.new_names[i], e.bytes, e.executable)
		j.new_ids[i] = file_id
		if !written {return false}
	}
	return sync_fd(bundle) && sync_fd(j.stage) && holds(bundle, j.req.tree, j.allocator)
}

@(private)
gate_of :: proc(j: ^Job) -> wc.Gate {
	g: wc.Gate
	g.fence = wc.same_evidence(j.req.selected, j.req.host.head(j.req.host.data))
	fd, existing, ok := walk(j.parent_path, j.req.forbidden)
	if ok {
		m, private := private_dir(fd)
		g.parent = existing == len(j.parent_path) && private && m.id == j.parent_id
		close_fd(fd)
	}
	if j.target == .Absent {
		_, found, named := named_meta(j.parent, &j.leaf)
		g.leaf = named && !found
		g.inventory = true
	} else {
		g.leaf = child_is(j.parent, &j.leaf, j.target_id)
		g.inventory = child_holds(j.parent, &j.leaf, j.target_id, j.old.entries[:j.old.count], j.allocator)
	}
	g.stage = child_is(j.parent, &j.stage_name, j.stage_id) &&
		child_holds(j.stage, &j.inner, j.bundle_id, j.req.tree, j.allocator)
	return g
}

// Undo a published but uncommitted rename. Never moves an entry it does not own.
@(private)
restore :: proc(j: ^Job, exchanged: bool) -> bool {
	leaf_is_new := child_is(j.parent, &j.leaf, j.bundle_id)
	old_in_stage := exchanged && child_is(j.stage, &j.inner, j.target_id)
	switch wc.recover(true, false, exchanged, leaf_is_new, old_in_stage) {
	case .Exchange_Back:
		if copy_renameatx(j.stage, cstr(&j.inner), j.parent, cstr(&j.leaf), RENAME_SWAP) != 0 {return false}
		if !child_holds(j.parent, &j.leaf, j.target_id, j.old.entries[:j.old.count], j.allocator) {return false}
	case .Withdraw_New:
		if copy_renameatx(j.parent, cstr(&j.leaf), j.stage, cstr(&j.inner), RENAME_EXCL) != 0 {return false}
		_, found, ok := named_meta(j.parent, &j.leaf)
		if found || !ok {return false}
	case .Unchanged, .Report_Committed, .Keep_Both:
		return false
	}
	return sync_fd(j.parent) && sync_fd(j.stage)
}

@(private)
run :: proc(j: ^Job, r: ^Report) -> Status {
	req := j.req
	fd, existing, walked := walk(j.parent_path, req.forbidden)
	if !walked {return .Unsafe_Destination}
	hold(j, fd)
	missing, private := open_parent(j, fd, existing)
	if !private {return .Unsafe_Destination}
	prefix := stage_prefix(j.leaf_name)
	j.target = .Absent
	if !missing {
		if !lock_dir(j.parent) {return .Busy}
		old_stage, found, ok := remnant(j.parent, &prefix)
		if !ok {return .Unsafe_Destination}
		if found {
			report_path(r, j.parent_path, text(&old_stage))
			return .Recovery_Required
		}
		if status := inspect_target(j); status != .Published {return status}
	}
	switch wc.decide(req.selected, req.host.head(req.host.data), j.target, req.overwrite) {
	case .Stale:
		return .Stale
	case .Exists:
		return .Exists
	case .Foreign:
		return .Foreign
	case .Create, .Replace:
	}
	if !observe(req.host, .Validated) {return .Failed}
	if missing {
		if !create_parents(j, existing) || !lock_dir(j.parent) || !observe(req.host, .Parents_Created) {return .Failed}
		old_stage, found, ok := remnant(j.parent, &prefix)
		if !ok {return .Failed}
		if found {
			report_path(r, j.parent_path, text(&old_stage))
			return .Recovery_Required
		}
	}
	if !build_stage(j) || !observe(req.host, .Staged) || !observe(req.host, .Before_Publish) {return .Failed}
	gate := gate_of(j)
	if !wc.may_publish(gate) {
		if !gate.fence {return .Stale}
		return .Failed
	}
	exchanged := j.target != .Absent
	flags := RENAME_EXCL
	if exchanged {flags = RENAME_SWAP}
	if copy_renameatx(j.stage, cstr(&j.inner), j.parent, cstr(&j.leaf), flags) != 0 {return .Failed}
	ok := observe(req.host, .Published)
	ok = ok && child_holds(j.parent, &j.leaf, j.bundle_id, req.tree, j.allocator)
	if exchanged {
		ok = ok && child_holds(j.stage, &j.inner, j.target_id, j.old.entries[:j.old.count], j.allocator)
	}
	ok = ok && sync_fd(j.parent) && sync_fd(j.stage)
	ok = ok && observe(req.host, .Before_Commit)
	if !ok {
		if restore(j, exchanged) {return .Failed}
		report_path(r, j.parent_path, text(&j.stage_name))
		j.stage = -1 // retained
		j.made_count = 0
		return .Recovery_Required
	}
	// Committed. Only the authorized displaced inventory is retired now.
	clean := observe(req.host, .Committed)
	if clean && exchanged {
		clean = retire(j.stage, &j.inner, j.target_id, j.old.names[:j.old.count], j.old.ids[:j.old.count])
	}
	clean = clean && remove_empty(j.parent, &j.stage_name, j.stage_id) && sync_fd(j.parent)
	j.stage = -1
	j.made_count = 0
	if !clean {
		report_path(r, j.parent_path, text(&j.stage_name))
		return .Committed_Unclean
	}
	return .Published
}

// Publish the tree as the destination directory. A refusal or failure keeps the
// old bytes. The allocator owns only temporary reads, released before return.
publish :: proc(req: ^Request, a: mem.Allocator) -> (r: Report) {
	if req == nil || req.host.head == nil || req.host.owned == nil {
		r.status = .Invalid_Bundle
		return
	}
	parent_path, leaf, split := wc.split_destination(req.destination)
	if !split {
		r.status = .Invalid_Destination
		return
	}
	if !valid_tree(req.tree) {
		r.status = .Invalid_Bundle
		return
	}
	j, err := new(Job, a)
	if err != nil {
		r.status = .Out_Of_Memory
		return
	}
	defer free(j, a)
	j.req, j.allocator, j.parent_path, j.leaf_name = req, a, parent_path, leaf
	j.parent, j.stage = -1, -1
	j.leaf, _ = name_of(leaf)
	j.inner, _ = name_of(INNER)
	r.status = run(j, &r)
	if r.status != .Published && r.status != .Committed_Unclean {
		stage_name := j.stage_name
		if !drop_stage(j) || !drop_parents(j) {
			if r.status != .Recovery_Required {
				report_path(&r, parent_path, text(&stage_name))
				r.status = .Recovery_Required
			}
		}
	}
	release_tree(&j.old, a)
	for i := j.held_count - 1; i >= 0; i -= 1 {close_fd(j.held[i])}
	return
}
