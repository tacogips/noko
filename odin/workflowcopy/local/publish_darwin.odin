#+build darwin
// Descriptor publication of a private bundle. Every handle and recovery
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

// The buffer of one tree comparison.
@(private)
COMPARE_CHUNK :: 64 * 1024

// Defined only for tests/workflow_copy/consumer. No shipped build sets it.
FAULTS :: #config(WFC_FAULTS, false)

// The calls a consumer build can fail. A failed release is reported after the real one.
Fault :: enum u8 {
	Reopen, Chmod, Private, File_Close, Bundle_Close, Short_Read, Growth, Probe,
	Read_Close, Stream_Close, Dir_Close, Walk_Close, Retire_Close, Held_Close, Final_Sync,
}

when FAULTS {
	// The call of each kind that fails, counted from 1. 0 fails none.
	fault_at: [Fault]int
	// The calls of each kind made so far, for the consumer's release counts.
	fault_seen: [Fault]int
}

// Whether this call of `kind` is to fail. Always false in a shipped build.
@(private)
faulted :: proc(kind: Fault) -> bool {
	when FAULTS {
		fault_seen[kind] += 1
		return fault_seen[kind] == fault_at[kind]
	} else {
		return false
	}
}

Identity :: struct {
	device, inode: u64,
}

// Boundaries at which a host or a test consumer may observe or interrupt.
Point :: enum u8 {Validated, Parents_Created, Staged, Before_Publish, Published, Before_Commit, Committed}

// What a checked ownership callback established. The zero value proves nothing.
Proof :: enum u8 {Unavailable, Match, Mismatch, Out_Of_Memory}

Host :: struct {
	data:    rawptr,
	// The current catalog head of the selected source.
	head:    proc(data: rawptr) -> wc.Evidence,
	// True when the tree is the complete export of a verified revision.
	owned:   proc(data: rawptr, tree: []wc.Entry) -> bool,
	// Optional and preferred over owned. Only Match proves ownership; Unavailable and
	// Out_Of_Memory end the publication before staging.
	prove:   proc(data: rawptr, tree: []wc.Entry) -> Proof,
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

// Releases once. false: the release failed.
@(private)
close_checked :: proc(fd: i32, kind: Fault) -> bool {
	released := posix.close(posix.FD(fd)) == .OK
	return !faulted(kind) && released
}

// Releases the stream and its descriptor once. false: the release failed.
@(private)
close_stream :: proc(stream: posix.DIR) -> bool {
	released := posix.closedir(stream) == .OK
	return !faulted(.Stream_Close) && released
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
		released := close_checked(current, .Walk_Close)
		current = child
		if !released {return -1, 0, false}
		existing = end
		start = end + 1
	}
	keep = true
	return current, existing, true
}

// The named child is exactly this directory and holds exactly this tree.
@(private)
child_holds :: proc(j: ^Job, parent: i32, name: ^Name, id: Identity, old: bool) -> bool {
	fd := open_dir_at(parent, name)
	if fd < 0 {return false}
	m, ok := private_dir(fd)
	matched := ok && m.id == id && child_is(parent, name, id) && job_holds(j, fd, id, old)
	released := close_checked(fd, .Dir_Close)
	return matched && released && child_is(parent, name, id)
}

@(private)
job_holds :: proc(j: ^Job, fd: i32, id: Identity, old: bool) -> bool {
	index := &j.new_index
	if old {index = &j.old.nested}
	if index.rows != nil {return index_holds(fd, id, index, j.req.forbidden, j.allocator, false)}
	if old {return holds(fd, tree_entries(&j.old), j.old.ids[:j.old.count], j.allocator)}
	return holds(fd, j.req.tree, j.new_ids[:len(j.req.tree)], j.allocator)
}

@(private)
child_is :: proc(parent: i32, n: ^Name, id: Identity) -> bool {
	m, found, ok := named_meta(parent, n)
	return found && ok && m.id == id
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	for {
		if posix.fsync(posix.FD(fd)) == .OK {return true}
		if posix.errno() != .EINTR {return false}
	}
}

// made: this call created the name. A made directory with fd -1 was not acquired:
// its ownership is uncertain and nothing removes it by name.
@(private)
make_dir :: proc(parent: i32, n: ^Name) -> (fd: i32, id: Identity, made: bool) {
	if posix.mkdirat(posix.FD(parent), cstr(n), transmute(posix.mode_t)u16(0o700)) != .OK {return -1, {}, false}
	named, found, got := named_meta(parent, n)
	if !got || !found || !is_dir(named) || named.uid != u64(posix.geteuid()) {return -1, {}, true}
	fd = open_dir_at(parent, n)
	if faulted(.Reopen) {
		close_fd(fd)
		return -1, {}, true
	}
	if fd < 0 {return -1, {}, true}
	opened, identified := fd_meta(fd)
	if !identified || opened != named {
		close_fd(fd)
		return -1, {}, true
	}
	changed := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) == .OK
	if faulted(.Chmod) || !changed {
		close_fd(fd)
		return -1, {}, true
	}
	m, ok := private_dir(fd)
	if faulted(.Private) || !ok || !still_named(parent, n, m) {
		close_fd(fd)
		return -1, {}, true
	}
	return fd, m.id, true
}

// The identity is returned also on failure, for the guarded removal.
@(private)
write_file :: proc(dir: i32, n: ^Name, bytes: []u8, executable: bool) -> (Identity, bool) {
	mode: u16 = executable ? 0o700 : 0o600
	fd := i32(posix.openat(posix.FD(dir), cstr(n), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)mode))
	if fd < 0 {return {}, false}
	id, written := fill_file(fd, bytes, mode)
	closed := close_checked(fd, .File_Close)
	return id, written && closed
}

@(private)
fill_file :: proc(fd: i32, bytes: []u8, mode: u16) -> (Identity, bool) {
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
retire :: proc(stage: i32, inner: ^Name, id: Identity, names: []Name, ids: []Identity, complete: []wc.Entry = nil) -> bool {
	fd := open_dir_at(stage, inner)
	if fd < 0 {return false}
	emptied := retire_files(fd, id, names, ids, complete)
	released := close_checked(fd, .Retire_Close)
	return emptied && released && remove_empty(stage, inner, id) && sync_fd(stage)
}

@(private)
retire_files :: proc(fd: i32, id: Identity, names: []Name, ids: []Identity, complete: []wc.Entry = nil) -> bool {
	m, ok := private_dir(fd)
	if !ok || m.id != id {return false}
	listing: Tree
	if !list_names(fd, &listing) || listing.overflow || listing.count > len(names) {return false}
	expected := 0
	for identity in ids {
		if identity != (Identity{}) {expected += 1}
	}
	if listing.count != expected {return false}
	chunk: [COMPARE_CHUNK]u8
	for i in 0 ..< listing.count {
		n := &listing.names[i]
		known := false
		for &candidate, j in names {
			if text(&candidate) != text(n) {continue}
			meta, directory, safe := listed_entry(fd, n)
			if !safe || directory || meta.id != ids[j] {return false}
			file := open_listed(fd, n, meta)
			if file < 0 {return false}
			matched := true
			if complete != nil {
				entry := complete[j]
				matched = meta.size == i64(len(entry.bytes)) && entry.executable == (meta.mode & 0o7777 == 0o700) &&
					open_holds(file, entry.bytes, chunk[:], false)
			}
			released := posix.close(posix.FD(file)) == .OK
			if !matched || !released || !still_named(fd, n, meta) {return false}
			known = true
			break
		}
		if !known {return false}
	}
	for &n, j in names {
		if ids[j] == (Identity{}) {continue}
		meta, directory, safe := listed_entry(fd, &n)
		if !safe || directory || meta.id != ids[j] || posix.unlinkat(posix.FD(fd), cstr(&n), {}) != .OK {return false}
	}
	return sync_fd(fd)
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

@(private)
report_kept :: proc(r: ^Report, path: string) {
	r.path_len = copy(r.path[:], path)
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
	leaf, found, ok = find_prefixed(stream, prefix)
	// A found stage stays evidence. An absent one needs a released stream.
	if !close_stream(stream) && !found {ok = false}
	return
}

@(private)
find_prefixed :: proc(stream: posix.DIR, prefix: ^Name) -> (leaf: Name, found, ok: bool) {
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
Parent :: struct {
	above: i32,
	name:  Name,
	id:    Identity, // zero when the directory was not acquired
	end:   int, // its path is parent_path[:end]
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
	stage_made: bool, // the stage name was created, acquired or not
	stage_id:   Identity,
	bundle_id:  Identity,
	new_names:  [MAX_ENTRIES]Name,
	new_ids:    [MAX_ENTRIES]Identity,
	new_index:  Tree_Index,
}

@(private)
hold :: proc(j: ^Job, fd: i32) {
	j.held[j.held_count] = fd
	j.held_count += 1
}

// Removes the created parents, deepest first, each by identity. The first one that
// stays ends the removal: `kept` is its path.
@(private)
drop_parents :: proc(j: ^Job) -> (kept: string, clean: bool) {
	for i := j.made_count - 1; i >= 0; i -= 1 {
		p := &j.made[i]
		if !remove_empty(p.above, &p.name, p.id) {
			j.made_count = 0
			return j.parent_path[:p.end], false
		}
	}
	j.made_count = 0
	return "", true
}

// Remove the unpublished stage. false keeps it for recovery.
@(private)
drop_stage :: proc(j: ^Job) -> bool {
	// Created but never acquired: it is kept.
	if j.stage < 0 {return !j.stage_made}
	if !child_is(j.parent, &j.stage_name, j.stage_id) {return false}
	if j.bundle_id != (Identity{}) && !retire_new(j) {
		return false
	}
	return remove_empty(j.parent, &j.stage_name, j.stage_id)
}

@(private)
retire_new :: proc(j: ^Job) -> bool {
	if j.new_index.rows != nil {
		return retire_index(j.stage, &j.inner, j.bundle_id, &j.new_index, j.req.forbidden, j.allocator, true)
	}
	n := len(j.req.tree)
	return retire(j.stage, &j.inner, j.bundle_id, j.new_names[:n], j.new_ids[:n])
}

@(private)
retire_old :: proc(j: ^Job) -> bool {
	if !child_is(j.parent, &j.stage_name, j.stage_id) {return false}
	if j.old.nested.rows != nil {
		return retire_index(j.stage, &j.inner, j.target_id, &j.old.nested, j.req.forbidden, j.allocator, false)
	}
	n := j.old.count
	return retire(j.stage, &j.inner, j.target_id, j.old.names[:n], j.old.ids[:n], j.old.entries[:n])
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
	status := observe_target(j, fd, m.id)
	// An observation whose release failed proves no ownership.
	if !close_checked(fd, .Dir_Close) && j.target == .Owned {j.target = .Foreign}
	return status
}

// The open directory at the leaf. Sets j.target to Owned only with proof.
@(private)
observe_target :: proc(j: ^Job, fd: i32, id: Identity) -> Status {
	full: [MAX_REPORT_PATH]u8
	n := copy(full[:], j.parent_path)
	if j.parent_path != "/" {n += copy(full[n:], "/")}
	n += copy(full[n:], j.leaf_name)
	if !spelled(fd, string(full[:n])) {return .Unsafe_Destination}
	// Without overwrite every present target is refused: neither its tree nor the
	// catalog history is read.
	if !j.req.overwrite {return .Published}
	opened, private := private_dir(fd)
	if !private || opened.id != id {return .Published}
	switch read_tree(fd, &j.old, j.req.forbidden, j.allocator) {
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Unsafe:
		return .Published
	case .Ok:
	}
	tree := tree_entries(&j.old)
	if j.req.host.prove == nil {
		if j.req.host.owned(j.req.host.data, tree) {j.target = .Owned}
		return .Published
	}
	switch j.req.host.prove(j.req.host.data, tree) {
	case .Match:
		j.target = .Owned
	case .Mismatch:
	case .Unavailable:
		return .Failed
	case .Out_Of_Memory:
		return .Out_Of_Memory
	}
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
			j.made[j.made_count] = {current, n, id, end}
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
	j.stage_made = made
	if fd < 0 {return false}
	j.stage, j.stage_id = fd, id
	hold(j, fd)
	bundle, bundle_id, _ := make_dir(j.stage, &j.inner)
	if bundle < 0 {return false}
	j.bundle_id = bundle_id
	filled := fill_bundle(j, bundle)
	// The stage is accepted only when the verified bundle also closed.
	closed := close_checked(bundle, .Bundle_Close)
	return filled && closed
}

// Writes, syncs and verifies the new tree inside the open bundle.
@(private)
fill_bundle :: proc(j: ^Job, bundle: i32) -> bool {
	if j.new_index.rows != nil {
		return fill_index(bundle, j.bundle_id, &j.new_index, -1) && sync_fd(j.stage) &&
			child_holds(j, j.stage, &j.inner, j.bundle_id, false)
	}
	for e, i in j.req.tree {
		n, ok := name_of(e.path)
		if !ok {return false}
		j.new_names[i] = n
		file_id, written := write_file(bundle, &j.new_names[i], e.bytes, e.executable)
		j.new_ids[i] = file_id
		if !written {return false}
	}
	return sync_fd(bundle) && sync_fd(j.stage) && job_holds(j, bundle, j.bundle_id, false)
}

@(private)
parent_holds :: proc(j: ^Job) -> bool {
	fd, existing, ok := walk(j.parent_path, j.req.forbidden)
	if !ok {return false}
	m, private := private_dir(fd)
	released := close_checked(fd, .Dir_Close)
	return released && existing == len(j.parent_path) && private && m.id == j.parent_id
}

@(private)
gate_of :: proc(j: ^Job) -> wc.Gate {
	g: wc.Gate
	g.fence = wc.same_evidence(j.req.selected, j.req.host.head(j.req.host.data))
	g.parent = parent_holds(j)
	if j.target == .Absent {
		_, found, named := named_meta(j.parent, &j.leaf)
		g.leaf = named && !found
		g.inventory = true
	} else {
		g.leaf = child_is(j.parent, &j.leaf, j.target_id)
		g.inventory = child_holds(j, j.parent, &j.leaf, j.target_id, true)
	}
	g.stage = child_is(j.parent, &j.stage_name, j.stage_id) &&
		child_holds(j, j.stage, &j.inner, j.bundle_id, false)
	return g
}

// Undo a published but uncommitted rename. Never moves an entry it does not own.
@(private)
restore :: proc(j: ^Job, exchanged: bool) -> bool {
	if !child_is(j.parent, &j.stage_name, j.stage_id) {return false}
	leaf_is_new := child_is(j.parent, &j.leaf, j.bundle_id)
	old_in_stage := exchanged && child_is(j.stage, &j.inner, j.target_id)
	switch wc.recover(true, false, exchanged, leaf_is_new, old_in_stage) {
	case .Exchange_Back:
		if copy_renameatx(j.stage, cstr(&j.inner), j.parent, cstr(&j.leaf), RENAME_SWAP) != 0 {return false}
		if !child_holds(j, j.parent, &j.leaf, j.target_id, true) {return false}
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
	ok = ok && child_holds(j, j.parent, &j.leaf, j.bundle_id, false)
	if exchanged {
		ok = ok && child_holds(j, j.stage, &j.inner, j.target_id, true)
	}
	ok = ok && sync_fd(j.parent) && sync_fd(j.stage)
	ok = ok && observe(req.host, .Before_Commit)
	if ok && (j.new_index.rows != nil || j.old.nested.rows != nil) {
		ok = parent_holds(j) && child_is(j.parent, &j.stage_name, j.stage_id) &&
			child_holds(j, j.parent, &j.leaf, j.bundle_id, false) &&
			(!exchanged || child_holds(j, j.stage, &j.inner, j.target_id, true))
	}
	if !ok {
		if restore(j, exchanged) {return .Failed}
		report_path(r, j.parent_path, text(&j.stage_name))
		j.stage, j.stage_made = -1, false // retained
		j.made_count = 0
		return .Recovery_Required
	}
	// Committed. Only the authorized displaced inventory is retired now.
	clean := observe(req.host, .Committed)
	if clean && exchanged {
		clean = retire_old(j)
	}
	removed := clean && remove_empty(j.parent, &j.stage_name, j.stage_id)
	confirmed := false
	if removed {
		synced := sync_fd(j.parent)
		confirmed = !faulted(.Final_Sync) && synced
	}
	j.stage, j.stage_made = -1, false
	j.made_count = 0
	if confirmed {return .Published}
	// Once the stage is gone, the parent is what remains to inspect.
	if removed {
		report_kept(r, j.parent_path)
	} else {
		report_path(r, j.parent_path, text(&j.stage_name))
	}
	return .Committed_Unclean
}

// Publish the tree as the destination directory. A refusal or failure keeps the
// old bytes. The allocator owns only temporary reads and comparison buffers, all
// released before return.
publish :: proc(req: ^Request, a: mem.Allocator) -> (r: Report) {
	if req == nil || req.host.head == nil || (req.host.owned == nil && req.host.prove == nil) {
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
	if !flat_tree(req.tree) {
		rows, alloc_err := make([]Tree_Row, len(req.tree), a)
		if alloc_err != nil {r.status = .Out_Of_Memory; return}
		j.new_index = {entries = req.tree, rows = rows, count = len(req.tree)}
		index_parents(&j.new_index)
	}
	r.status = run(j, &r)
	if r.status != .Published && r.status != .Committed_Unclean {
		// A kept stage is the evidence to report: it lies inside any created parent.
		if !drop_stage(j) {
			if r.status != .Recovery_Required {
				report_path(&r, parent_path, text(&j.stage_name))
				r.status = .Recovery_Required
			}
		} else if kept, clean := drop_parents(j); !clean {
			if r.status != .Recovery_Required {
				report_kept(&r, kept)
				r.status = .Recovery_Required
			}
		}
	}
	release_index(&j.new_index, false, a)
	release_tree(&j.old, a)
	released := true
	for i := j.held_count - 1; i >= 0; i -= 1 {
		if !close_checked(j.held[i], .Held_Close) {released = false}
	}
	// A refusal or a recovery keeps its own evidence. After commit the new bytes stay.
	if !released && r.status == .Published {
		r.status = .Committed_Unclean
		report_kept(&r, parent_path)
	}
	return
}
