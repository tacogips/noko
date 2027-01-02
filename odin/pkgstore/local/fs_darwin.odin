#+build darwin
// Descriptor-relative, no-follow filesystem operations. Callers run inside an
// arena, so returned strings are not freed one by one.
package pkgstore_local

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import store "../../pkgstore"
import view "../../pkgview"
import "../../renameexcl"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
LOCK_SHARED :: 1
@(private)
LOCK_EXCLUSIVE :: 2
@(private)
LOCK_NONBLOCK :: 4
@(private)
TYPE_MASK :: 0o170000
@(private)
TYPE_DIRECTORY :: 0o040000
@(private)
TYPE_REGULAR :: 0o100000

@(private)
Stat_Result :: enum u8 {
	Found,
	Absent,
	Failed,
}

// The object a name referred to when it was looked at.
@(private)
Identity :: struct {
	device, inode: u64,
}

@(private)
Meta :: struct {
	size, links: u64,
	mode:        u32,
	id:          Identity,
}

@(private)
Path_Buffer :: [1024]u8

// A NUL-terminated copy in caller storage. nil, which every system call
// refuses, when s holds a NUL or does not fit: a name is never shortened.
@(private)
cstr :: proc(s: string, buffer: ^Path_Buffer) -> cstring {
	if len(s) >= len(buffer) || strings.index_byte(s, 0) >= 0 {return nil}
	copy(buffer[:], s)
	buffer[len(s)] = 0
	return cstring(&buffer[0])
}

// "" when the base is missing or the result cannot be allocated.
@(private)
join :: proc(base, rel: string) -> string {
	if base == "" {return ""}
	if rel == "" {return base}
	separator := "" if strings.has_suffix(base, "/") else "/"
	out, err := strings.concatenate({base, separator, rel})
	return out if err == nil else ""
}

// Lexical standardization of a typed path against an absolute base. "" when any
// part cannot be built, so a lost component never yields a shorter path.
@(private)
lexical :: proc(base, path: string) -> string {
	full := path if strings.has_prefix(path, "/") else join(base, path)
	if full == "" {return ""}
	parts, parts_err := make([dynamic]string)
	if parts_err != nil {return ""}
	rest := full
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		switch part {
		case "", ".":
		case "..":
			if len(parts) > 0 {pop(&parts)}
		case:
			if count, err := append(&parts, part); err != nil || count != 1 {return ""}
		}
	}
	joined, join_err := strings.join(parts[:], "/")
	if join_err != nil {return ""}
	out, out_err := strings.concatenate({"/", joined})
	return out if out_err == nil else ""
}

@(private)
parent_of :: proc(path: string) -> (string, string) {
	slash := strings.last_index_byte(path, '/')
	if slash < 0 {return ".", path}
	return path[:max(slash, 1)], path[slash + 1:]
}

// True when inner equals outer or lies below it, by whole components.
@(private)
within :: proc(outer, inner: string) -> bool {
	if !strings.has_prefix(inner, outer) {return false}
	return len(inner) == len(outer) || outer == "/" || inner[len(outer)] == '/'
}

@(private)
is_dir :: proc(m: Meta) -> bool {return m.mode & TYPE_MASK == TYPE_DIRECTORY}
@(private)
is_reg :: proc(m: Meta) -> bool {return m.mode & TYPE_MASK == TYPE_REGULAR}

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta{u64(max(s.st_size, 0)), u64(s.st_nlink), u32(transmute(posix._mode_t)s.st_mode), {u64(s.st_dev), u64(s.st_ino)}}
}

@(private)
stat_at :: proc(dir: i32, name: string) -> (Meta, Stat_Result) {
	s: posix.stat_t
	b: Path_Buffer
	if posix.fstatat(posix.FD(dir), cstr(name, &b), &s, {.SYMLINK_NOFOLLOW}) == .OK {return meta_of(s), .Found}
	return {}, .Absent if c_errno()^ == ENOENT else .Failed
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
open_dir_at :: proc(dir: i32, name: string) -> i32 {
	b: Path_Buffer
	return i32(posix.openat(posix.FD(dir), cstr(name, &b), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

@(private)
private_mode :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

// Open an absolute normalized directory without following any link. With
// create, missing components are made private to the owner.
@(private)
open_dir :: proc(path: string, create := false) -> (fd: i32, result: Stat_Result) {
	if len(path) == 0 || path[0] != '/' {return -1, .Failed}
	current := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if current < 0 {return -1, .Failed}
	rest := path[1:]
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		child := open_dir_at(current, part)
		if child < 0 && c_errno()^ == ENOENT {
			if !create {
				close_fd(current)
				return -1, .Absent
			}
			b: Path_Buffer
			_ = posix.mkdirat(posix.FD(current), cstr(part, &b), private_mode(0o700))
			child = open_dir_at(current, part)
		}
		close_fd(current)
		if child < 0 {return -1, .Failed}
		current = child
	}
	return current, .Found
}

// Open path for an exclusive writer, creating what is missing, and make the
// entries of its last `managed` components durable in their parents. An entry
// that already exists is confirmed too: the confirmation after its creation may
// have failed.
@(private)
open_confirmed :: proc(w: ^Work, path: string, managed: int) -> (i32, Stat_Result) {
	base := path
	for _ in 0 ..< managed {base, _ = parent_of(base)}
	current, found := open_dir(base, true)
	if found != .Found {return -1, .Failed}
	rest := path[len(base):]
	for rest != "" {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		b: Path_Buffer
		_ = posix.mkdirat(posix.FD(current), cstr(part, &b), private_mode(0o700))
		child := open_dir_at(current, part)
		parent, known := identity_of(current)
		confirmed := child >= 0 && known && proceed(w, .Confirm_Parent, int(parent.inode)) && posix.fsync(posix.FD(current)) == .OK
		close_fd(current)
		if !confirmed {
			close_fd(child)
			return -1, .Failed
		}
		current = child
	}
	return current, .Found
}

// Sorted entry names without "." and "..".
@(private)
list_dir :: proc(fd: i32) -> ([]string, bool) {
	again := open_dir_at(fd, ".")
	if again < 0 {return nil, false}
	dir := posix.fdopendir(posix.FD(again))
	if dir == nil {
		close_fd(again)
		return nil, false
	}
	names := make([dynamic]string)
	for {
		c_errno()^ = 0
		entry := posix.readdir(dir)
		if entry == nil {break}
		name, clone_err := strings.clone_from_cstring(cstring(raw_data(entry.d_name[:])))
		if clone_err != nil {posix.closedir(dir); return nil, false}
		if name == "." || name == ".." {continue}
		if len(names) >= ENTRY_LIMIT {posix.closedir(dir); return nil, false}
		count, append_err := append(&names, name)
		if append_err != nil || count != 1 {posix.closedir(dir); return nil, false}
	}
	read_ok := c_errno()^ == 0
	close_ok := posix.closedir(dir) == .OK
	if !read_ok || !close_ok {return nil, false}
	slice.sort(names[:])
	return names[:], true
}

// Read one regular file of at most DOCUMENT_LIMIT bytes.
@(private)
read_at :: proc(dir: i32, name: string) -> ([]u8, Stat_Result) {
	b: Path_Buffer
	fd := i32(posix.openat(posix.FD(dir), cstr(name, &b), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, .Absent if c_errno()^ == ENOENT else .Failed}
	defer close_fd(fd)
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return nil, .Failed}
	m := meta_of(s)
	if !is_reg(m) || m.size > DOCUMENT_LIMIT {return nil, .Failed}
	size := int(m.size)
	buf, alloc_err := make([]u8, size + 1)
	if alloc_err != nil {return nil, .Failed}
	done := 0
	for done < len(buf) {
		want := len(buf) - done
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 {return nil, .Failed}
		if n == 0 {break}
		done += int(n)
	}
	if done != size {return nil, .Failed}
	return buf[:size], .Found
}

@(private)
read_path :: proc(path: string) -> ([]u8, Stat_Result) {
	parent, leaf := parent_of(path)
	dir, found := open_dir(parent)
	if found != .Found {return nil, found}
	defer close_fd(dir)
	return read_at(dir, leaf)
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		want := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
EEXIST :: 17

@(private)
Publication :: store.Publication

@(private)
publication_needs_rollback :: proc(p: Publication) -> bool {
	return store.publication_finish(p) == .Undo
}

// Replace one file atomically through a flushed private temporary. A failed
// directory sync after rename is distinct from failure before publication, and
// so is a destination that holds something other than the temporary created
// here: both are Visible. id names the created file, and only that file is
// transferred or removed. A temporary this call did not create is never removed.
// With bound, nothing is transferred once the live admissions directory changed.
@(private)
write_atomic_publication :: proc(dir: i32, name: string, data: []u8, mode: u16, exclusive := false, w: ^Work = nil, index := 0, bound: ^Binding = nil, sync := Step.Directory_Sync) -> (publication: Publication, id: Identity) {
	storage, gone: Path_Buffer
	b: Path_Buffer
	temporary: string
	fd: i32 = -1
	for attempt in 0 ..< 16 {
		temporary = fmt.bprintf(storage[:], ".%s.tmp-%d-%d", name, posix.getpid(), attempt)
		fd = i32(posix.openat(posix.FD(dir), cstr(temporary, &b), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, private_mode(mode)))
		if fd >= 0 || c_errno()^ != EEXIST {break}
	}
	if fd < 0 {return .Unpublished, {}}
	created, known := identity_of(fd)
	written := known && write_all(fd, data) && posix.fchmod(posix.FD(fd), private_mode(mode)) == .OK && posix.fsync(posix.FD(fd)) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if !proceed(w, .File_Transfer, index) {written = false}
	renamed := false
	if written && closed {
		if exclusive {
			if bound == nil || binding_holds(bound) {
				switch move_owned(dir, temporary, name, created, .Transfer) {
				case .Moved: renamed = true
				case .None:
				case .Unresolved, .Stranded: return .Visible, created
				}
			}
		} else {
			// A replacing rename destroys what it replaces: look first, confirm after.
			m, found := stat_at(dir, temporary)
			if found == .Found && m.id == created && (bound == nil || binding_holds(bound)) && rename_at(dir, temporary, dir, name) {
				after, state := stat_at(dir, name)
				if state != .Found || after.id != created {return .Visible, created}
				renamed = true
			}
		}
	}
	if !renamed {
		if known {_ = remove_owned(dir, temporary, created, fmt.bprintf(gone[:], "%s.gone", temporary))}
		return .Unpublished, {}
	}
	if !proceed(w, sync, index) || posix.fsync(posix.FD(dir)) != .OK {return .Visible, created}
	return .Durable, created
}

@(private)
write_atomic :: proc(dir: i32, name: string, data: []u8, mode: u16) -> bool {
	publication, _ := write_atomic_publication(dir, name, data, mode)
	return publication == .Durable
}

// A directory sync a test can observe and refuse in place of the real one.
@(private)
sync_step :: proc(w: ^Work, dir: i32, step: Step, index := 0) -> bool {
	return proceed(w, step, index) && posix.fsync(posix.FD(dir)) == .OK
}

@(private)
rename_at :: proc(from_dir: i32, from: string, to_dir: i32, to: string) -> bool {
	a, b: Path_Buffer
	return posix.renameat(posix.FD(from_dir), cstr(from, &a), posix.FD(to_dir), cstr(to, &b)) == .OK
}

// Remove one entry and everything below it. Links are unlinked, never followed.
@(private)
remove_tree_checked :: proc(dir: i32, name: string) -> bool {
	b: Path_Buffer
	child := open_dir_at(dir, name)
	if child < 0 {
		if posix.unlinkat(posix.FD(dir), cstr(name, &b), {}) == .OK {return true}
		return c_errno()^ == ENOENT
	}
	names, ok := list_dir(child)
	if ok {
		for entry in names {
			if !remove_tree_checked(child, entry) {ok = false; break}
		}
	}
	if posix.close(posix.FD(child)) != .OK {ok = false}
	if !ok {return false}
	return posix.unlinkat(posix.FD(dir), cstr(name, &b), {.REMOVEDIR}) == .OK
}

// What one checked move left behind. The zero value refuses further effects.
@(private)
Move :: enum u8 {
	Unresolved, // unconfirmed: a contender was captured, or the old name does not hold the object
	None, // nothing is outstanding: the move did not happen, or the object is confirmed back
	Moved, // the destination holds the expected object
	Stranded, // moved, and the reversal failed: something is still at the destination
}

// Why an object is moved. It decides what may happen to anything else captured.
@(private)
Move_Purpose :: enum u8 {
	// A private stage or temporary, or a capture for removal: whatever was taken
	// goes back to the name it came from.
	Transfer,
	// An existing object leaves its public name. A different object found at
	// the destination is left there: moving it back would publish it.
	Set_Aside,
	// An existing object returns from its backup. Only that object counts.
	Restore,
}

// Move from to the free name to and keep the move only when it captured the
// expected object. A reversal never replaces a contender. After a failed
// inspection, an existing object counts as back only when from is confirmed to
// hold it. With w, a test can fail the inspection and the reversal.
@(private)
move_owned :: proc(dir: i32, from, to: string, id: Identity, purpose: Move_Purpose, w: ^Work = nil, inspect := Step.Inspect_Tree, reverse := Step.Reverse_Tree, index := 0) -> Move {
	if !rename_exclusive_at(dir, from, dir, to) {return .None}
	m: Meta
	found := Stat_Result.Failed
	if w == nil || proceed(w, inspect, index) {m, found = stat_at(dir, to)}
	if found == .Found && m.id == id {return .Moved}
	if purpose == .Set_Aside && found == .Found {return .Unresolved}
	if w != nil && !proceed(w, reverse, index) {return .Stranded}
	if !rename_exclusive_at(dir, to, dir, from) {return .Stranded}
	// A transfer's captured contender must be back, or else the expected object.
	expected := m.id if purpose == .Transfer && found == .Found else id
	back, state := stat_at(dir, from)
	return .None if state == .Found && back.id == expected else .Unresolved
}

// Remove an object this command owns. It is first captured under the private
// name trash, so a replacement at the public name is never traversed.
@(private)
remove_owned :: proc(dir: i32, name: string, id: Identity, trash: string) -> bool {
	return move_owned(dir, name, trash, id, .Transfer) == .Moved && remove_tree_checked(dir, trash)
}

// Keep any competing destination intact.
@(private)
rename_exclusive_at :: proc(from_dir: i32, from: string, to_dir: i32, to: string) -> bool {
	a, b: Path_Buffer
	return renameexcl.rename(posix.FD(from_dir), cstr(from, &a), posix.FD(to_dir), cstr(to, &b))
}

@(private)
identity_of :: proc(fd: i32) -> (Identity, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return meta_of(s).id, true
}

// The identities of fd and of every directory above it, root last. 0 on failure.
@(private)
ancestry :: proc(fd: i32, out: []Identity) -> int {
	current := open_dir_at(fd, ".")
	if current < 0 {return 0}
	defer close_fd(current)
	for count in 0 ..< len(out) {
		id, ok := identity_of(current)
		if !ok {return 0}
		if count > 0 && id == out[count - 1] {return count}
		out[count] = id
		parent := open_dir_at(current, "..")
		if parent < 0 {return 0}
		close_fd(current)
		current = parent
	}
	return 0
}

@(private)
Copy_Budget :: struct {
	entries: int,
	bytes:   u64,
}

@(private)
copy_file :: proc(from_dir, to_dir: i32, name: string, size: u64, executable: bool) -> bool {
	b: Path_Buffer
	source := i32(posix.openat(posix.FD(from_dir), cstr(name, &b), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if source < 0 {return false}
	defer close_fd(source)
	mode: u16 = 0o755 if executable else 0o644
	target := i32(posix.openat(posix.FD(to_dir), cstr(name, &b), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, private_mode(mode)))
	if target < 0 {return false}
	defer close_fd(target)
	chunk: [32 * 1024]u8
	left := size
	for left > 0 {
		want := int(min(left, u64(len(chunk))))
		n := posix.read(posix.FD(source), raw_data(chunk[:]), uint(want))
		if n <= 0 || !write_all(target, chunk[:int(n)]) {return false}
		left -= u64(n)
	}
	return posix.fchmod(posix.FD(target), private_mode(mode)) == .OK && posix.fsync(posix.FD(target)) == .OK
}

// Copy the regular files of a package tree. Ignored names stay behind. Links,
// special files and hard links are refused.
@(private)
copy_tree :: proc(from_dir, to_dir: i32, depth: int, budget: ^Copy_Budget) -> bool {
	if depth > DEPTH_LIMIT {return false}
	names, ok := list_dir(from_dir)
	if !ok {return false}
	for name in names {
		if view.ignored_name(name) {continue}
		budget.entries += 1
		if budget.entries > ENTRY_LIMIT {return false}
		m, found := stat_at(from_dir, name)
		if found != .Found {return false}
		if is_dir(m) {
			b: Path_Buffer
			if posix.mkdirat(posix.FD(to_dir), cstr(name, &b), private_mode(0o755)) != .OK {return false}
			source := open_dir_at(from_dir, name)
			target := open_dir_at(to_dir, name)
			copied := source >= 0 && target >= 0 && copy_tree(source, target, depth + 1, budget)
			close_fd(source)
			close_fd(target)
			if !copied {return false}
		} else if is_reg(m) && m.links == 1 {
			if m.size > FILE_LIMIT || TOTAL_LIMIT - budget.bytes < m.size {return false}
			budget.bytes += m.size
			if !copy_file(from_dir, to_dir, name, m.size, m.mode & 0o100 != 0) {return false}
		} else {
			return false
		}
	}
	return posix.fsync(posix.FD(to_dir)) == .OK
}

// Copy source_path into the new directory parent/name, which spelled names in
// full. created reports that this call made the directory id names: only then may
// the caller remove it. A directory that was made and not identified is left,
// empty, and recorded in w for the report.
@(private)
copy_into :: proc(w: ^Work, source_path: string, parent: i32, name, spelled: string) -> (id: Identity, created, ok: bool) {
	source, found := open_dir(source_path)
	if found != .Found {return {}, false, false}
	defer close_fd(source)
	b: Path_Buffer
	if !expect_residual(w, spelled) {return {}, false, false}
	if posix.mkdirat(posix.FD(parent), cstr(name, &b), private_mode(0o755)) != .OK {return {}, false, false}
	target: i32 = -1
	if proceed(w, .Created, 1) {target = open_dir_at(parent, name)}
	if target < 0 {
		keep_residual(w)
		return {}, false, false
	}
	defer close_fd(target)
	id, created = identity_of(target)
	if !created {
		keep_residual(w)
		return {}, false, false
	}
	budget: Copy_Budget
	return id, true, copy_tree(source, target, 0, &budget)
}
