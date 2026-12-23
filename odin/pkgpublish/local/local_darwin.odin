#+build darwin
// Package pkgpublish_local stages one package into a pinned, locked local
// registry, publishes it without replacing anything and undoes every change of
// a failed attempt. The caller owns the commit decision.
// All allocations use context.allocator. Callers pass an arena.
package pkgpublish_local

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import publish ".."
import view "../../pkgview"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^i32 ---
	@(private, link_name = "renameatx_np")
	c_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
LOCK_EXCLUSIVE_NONBLOCKING :: 2 | 4
@(private)
RENAME_NO_REPLACE :: u32(0x4)
@(private)
INDEX_LIMIT :: 16 * 1024 * 1024
@(private)
DEPTH_LIMIT :: 128
@(private)
S_TYPE :: 0o170000
@(private)
S_DIR :: 0o040000
@(private)
S_REG :: 0o100000

Registry :: struct {
	path:                                string,
	root, packages, records:             i32,
	made_packages, made_records:         bool,
	git:                                 bool,
	branch, previous:                    string,
	switched, created_branch, added:     bool,
	key:                                 string,
	staged_package, staged_record:       u64, // inode of each staged entry, 0 when none
	package_installed, record_installed: bool,
	index_replaced, had_index:           bool,
	old_index:                           []u8,
	committed:                           bool,
}

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s)
}

@(private)
mode_bits :: proc(mode: u16) -> posix.mode_t {
	return transmute(posix.mode_t)mode
}

@(private)
Entry :: struct {
	mode: u32,
	ino:  u64,
	uid:  u32,
	size: u64,
}

@(private)
entry_of :: proc(s: posix.stat_t) -> Entry {
	return Entry{u32(transmute(posix._mode_t)s.st_mode), u64(s.st_ino), u32(s.st_uid), u64(max(s.st_size, 0))}
}

@(private)
Presence :: enum u8 {
	Found,
	Absent,
	Failed,
}

@(private)
stat_at :: proc(dir: i32, name: string) -> (Entry, Presence) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), cstr(name), &s, {.SYMLINK_NOFOLLOW}) == .OK {return entry_of(s), .Found}
	return {}, .Absent if posix.errno() == .ENOENT else .Failed
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK
}

@(private)
open_dir_at :: proc(dir: i32, name: string) -> i32 {
	return i32(posix.openat(posix.FD(dir), cstr(name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

// Open an absolute normalized directory without following any link.
@(private)
open_absolute :: proc(path: string) -> i32 {
	if len(path) == 0 || path[0] != '/' {return -1}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	rest := path[1:]
	for cur >= 0 && len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		following := open_dir_at(cur, part)
		close_fd(cur)
		cur = following
	}
	return cur
}

@(private)
list_dir :: proc(fd: i32) -> ([]string, bool) {
	own := open_dir_at(fd, ".")
	if own < 0 {return nil, false}
	dir := posix.fdopendir(posix.FD(own))
	if dir == nil {
		close_fd(own)
		return nil, false
	}
	defer posix.closedir(dir)
	names := make([dynamic]string)
	for {
		c_errno()^ = 0
		found := posix.readdir(dir)
		if found == nil {break}
		name := strings.clone_from_cstring(cstring(raw_data(found.d_name[:])))
		if name == "." || name == ".." {continue}
		append(&names, name)
	}
	if c_errno()^ != 0 {return nil, false}
	slice.sort(names[:])
	return names[:], true
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		rest := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(rest))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

// Create one file exclusively with an exact mode, write and flush it.
@(private)
create_file :: proc(dir: i32, name: string, data: []u8, mode: u16) -> (ino: u64, ok: bool) {
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, mode_bits(0o600)))
	if fd < 0 {return 0, false}
	defer close_fd(fd)
	s: posix.stat_t
	if !write_all(fd, data) || posix.fchmod(posix.FD(fd), mode_bits(mode)) != .OK || !sync_fd(fd) || posix.fstat(posix.FD(fd), &s) != .OK {
		posix.unlinkat(posix.FD(dir), cstr(name), {})
		return 0, false
	}
	return u64(s.st_ino), true
}

// The bytes of one regular file, at most limit of them.
@(private)
read_file :: proc(dir: i32, name: string, limit: int) -> ([]u8, bool) {
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, false}
	defer close_fd(fd)
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || entry_of(s).mode & S_TYPE != S_REG {return nil, false}
	out := make([dynamic]u8)
	chunk: [32 * 1024]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), uint(len(chunk)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return nil, false}
		if n == 0 {return out[:], true}
		if len(out) + int(n) > limit {return nil, false}
		append(&out, ..chunk[:int(n)])
	}
}

@(private)
copy_file :: proc(from, to: i32, name: string, executable: bool) -> bool {
	source := i32(posix.openat(posix.FD(from), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if source < 0 {return false}
	defer close_fd(source)
	target := i32(posix.openat(posix.FD(to), cstr(name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, mode_bits(0o600)))
	if target < 0 {return false}
	defer close_fd(target)
	chunk: [32 * 1024]u8
	for {
		n := posix.read(posix.FD(source), raw_data(chunk[:]), uint(len(chunk)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return false}
		if n == 0 {break}
		if !write_all(target, chunk[:int(n)]) {return false}
	}
	return posix.fchmod(posix.FD(target), mode_bits(0o755 if executable else 0o644)) == .OK && sync_fd(target)
}

// Copy regular files and directories only. Ignored names, which hold the
// version control metadata, are never distributed.
@(private)
copy_tree :: proc(from, to: i32, depth: int) -> bool {
	if depth > DEPTH_LIMIT {return false}
	names, ok := list_dir(from)
	if !ok {return false}
	for name in names {
		if view.ignored_name(name) {continue}
		e, found := stat_at(from, name)
		if found != .Found {return false}
		switch e.mode & S_TYPE {
		case S_DIR:
			if posix.mkdirat(posix.FD(to), cstr(name), mode_bits(0o755)) != .OK {return false}
			source, target := open_dir_at(from, name), open_dir_at(to, name)
			copied := source >= 0 && target >= 0 && copy_tree(source, target, depth + 1)
			close_fd(source)
			close_fd(target)
			if !copied {return false}
		case S_REG:
			if !copy_file(from, to, name, e.mode & 0o100 != 0) {return false}
		case:
			return false
		}
	}
	return sync_fd(to)
}

@(private)
remove_tree :: proc(dir: i32, name: string, depth: int) -> bool {
	if depth > DEPTH_LIMIT {return false}
	child := open_dir_at(dir, name)
	if child < 0 {return false}
	names, ok := list_dir(child)
	for entry in names {
		e, found := stat_at(child, entry)
		if found == .Found && e.mode & S_TYPE == S_DIR {
			ok = remove_tree(child, entry, depth + 1) && ok
		} else {
			ok = posix.unlinkat(posix.FD(child), cstr(entry), {}) == .OK && ok
		}
	}
	close_fd(child)
	return ok && posix.unlinkat(posix.FD(dir), cstr(name), {.REMOVEDIR}) == .OK
}

@(private)
stage_name :: proc() -> string {
	return fmt.aprintf(".noko-publish-%d", posix.getpid())
}

// Pin and lock the registry root. The lock lasts until close.
open :: proc(path: string) -> (r: Registry, err: string) {
	r.root, r.packages, r.records = -1, -1, -1
	r.path = path
	r.root = open_absolute(path)
	if r.root < 0 {return r, "cannot open the registry checkout"}
	s: posix.stat_t
	if posix.fstat(posix.FD(r.root), &s) != .OK {return r, "cannot open the registry checkout"}
	e := entry_of(s)
	trusted := e.uid == 0 || e.uid == u32(posix.geteuid())
	if !trusted || (e.mode & 0o022 != 0 && e.mode & 0o1000 == 0) {return r, "unsafe registry checkout permissions"}
	if c_flock(r.root, LOCK_EXCLUSIVE_NONBLOCKING) != 0 {return r, "registry is busy"}
	marker, found := stat_at(r.root, ".git")
	if found == .Failed || (found == .Found && marker.mode & S_TYPE != S_DIR) {return r, "unsupported registry checkout"}
	r.git = found == .Found
	return r, ""
}

close :: proc(r: ^Registry) {
	close_fd(r.records)
	close_fd(r.packages)
	close_fd(r.root)
	r.root, r.packages, r.records = -1, -1, -1
}

// True when a Git checkout has any uncommitted or untracked change.
dirty :: proc(r: ^Registry) -> (bool, string) {
	if !r.git {return false, ""}
	out, code, ran := git(r.path, "status", "--porcelain")
	if !ran || code != 0 {return false, "cannot inspect the registry checkout"}
	return out != "", ""
}

// Check out the publication branch, creating it when it does not exist.
switch_branch :: proc(r: ^Registry, branch: string) -> string {
	if !r.git {return ""}
	FAILED :: "cannot check out the publication branch"
	out, code, ran := git(r.path, "symbolic-ref", "-q", "--short", "HEAD")
	if ran && code != 0 {out, code, ran = git(r.path, "rev-parse", "HEAD")}
	if !ran || code != 0 {return FAILED}
	r.previous, r.branch = strings.trim_right_space(out), branch
	_, exists, checked := git(r.path, "show-ref", "--verify", "--quiet", strings.concatenate({"refs/heads/", branch}))
	if !checked || exists > 1 {return FAILED}
	if exists == 0 {
		_, code, ran = git(r.path, "checkout", "-q", branch, "--")
	} else {
		_, code, ran = git(r.path, "checkout", "-q", "-b", branch)
	}
	if !ran || code != 0 {return FAILED}
	r.switched, r.created_branch = r.previous != branch, exists != 0
	return ""
}

// True when the package folder or its record already exists.
occupied :: proc(r: ^Registry, key: string) -> (bool, string) {
	UNSAFE :: "unsafe registry folder"
	record := strings.concatenate({key, ".json"})
	for pair in ([][2]string{{publish.PACKAGES_FOLDER, key}, {publish.RECORDS_FOLDER, record}}) {
		folder, found := stat_at(r.root, pair[0])
		if found == .Absent {continue}
		if found != .Found || folder.mode & S_TYPE != S_DIR {return false, UNSAFE}
		fd := open_dir_at(r.root, pair[0])
		if fd < 0 {return false, UNSAFE}
		_, at := stat_at(fd, pair[1])
		close_fd(fd)
		if at == .Failed {return false, UNSAFE}
		if at == .Found {return true, ""}
	}
	return false, ""
}

@(private)
ensure_folder :: proc(root: i32, name: string) -> (fd: i32, made: bool) {
	if posix.mkdirat(posix.FD(root), cstr(name), mode_bits(0o755)) == .OK {
		made = true
	} else if posix.errno() != .EEXIST {
		return -1, false
	}
	return open_dir_at(root, name), made
}

// Copy the source into a private folder below packages. The returned path is
// verified by the caller before install.
stage :: proc(r: ^Registry, source, key: string) -> (path: string, err: string) {
	FAILED :: "cannot stage the publication"
	r.key = key
	r.packages, r.made_packages = ensure_folder(r.root, publish.PACKAGES_FOLDER)
	r.records, r.made_records = ensure_folder(r.root, publish.RECORDS_FOLDER)
	if r.packages < 0 || r.records < 0 {return "", FAILED}
	name := stage_name()
	if posix.mkdirat(posix.FD(r.packages), cstr(name), mode_bits(0o700)) != .OK {return "", FAILED}
	target := open_dir_at(r.packages, name)
	if target < 0 {return "", FAILED}
	defer close_fd(target)
	s: posix.stat_t
	if posix.fstat(posix.FD(target), &s) != .OK {return "", FAILED}
	r.staged_package = u64(s.st_ino)
	from := open_absolute(source)
	if from < 0 {return "", FAILED}
	defer close_fd(from)
	if !copy_tree(from, target, 0) || posix.fchmod(posix.FD(target), mode_bits(0o755)) != .OK {return "", FAILED}
	return strings.concatenate({r.path, "/", publish.PACKAGES_FOLDER, "/", name}), ""
}

// Stage the record and keep the current index bytes for rollback.
stage_record :: proc(r: ^Registry, content: string) -> string {
	ino, ok := create_file(r.records, stage_name(), transmute([]u8)content, 0o644)
	if !ok {return "cannot stage the publication record"}
	r.staged_record = ino
	_, found := stat_at(r.root, publish.INDEX_FILE)
	if found == .Failed {return "cannot read the registry index"}
	if found == .Found {
		data, read := read_file(r.root, publish.INDEX_FILE, INDEX_LIMIT)
		if !read {return "cannot read the registry index"}
		r.old_index, r.had_index = data, true
	}
	return ""
}

// Publish the staged package and record without replacing anything.
install :: proc(r: ^Registry) -> string {
	FAILED :: "cannot publish into the registry"
	name, key := cstr(stage_name()), cstr(r.key)
	if c_renameatx(r.packages, name, r.packages, key, RENAME_NO_REPLACE) != 0 {return FAILED}
	r.package_installed = true
	record := cstr(strings.concatenate({r.key, ".json"}))
	if !sync_fd(r.packages) || c_renameatx(r.records, name, r.records, record, RENAME_NO_REPLACE) != 0 {return FAILED}
	r.record_installed = true
	if !sync_fd(r.records) || !sync_fd(r.root) {return FAILED}
	return ""
}

// Replace the index through the pinned root descriptor.
@(private)
replace_index :: proc(r: ^Registry, data: []u8) -> bool {
	name := stage_name()
	if _, ok := create_file(r.root, name, data, 0o644); !ok {return false}
	if c_renameatx(r.root, cstr(name), r.root, publish.INDEX_FILE, 0) != 0 {
		posix.unlinkat(posix.FD(r.root), cstr(name), {})
		return false
	}
	return true
}

publish_index :: proc(r: ^Registry, content: string) -> string {
	FAILED :: "cannot publish the registry index"
	if !replace_index(r, transmute([]u8)content) {return FAILED}
	r.index_replaced = true
	if !sync_fd(r.root) {return FAILED}
	return ""
}

@(private)
published_paths :: proc(r: ^Registry) -> [3]string {
	return {
		strings.concatenate({publish.PACKAGES_FOLDER, "/", r.key}),
		strings.concatenate({publish.RECORDS_FOLDER, "/", r.key, ".json"}),
		publish.INDEX_FILE,
	}
}

// Commit the published paths of a Git checkout. After this the publication is
// permanent and rollback does nothing.
record_commit :: proc(r: ^Registry) -> string {
	FAILED :: "cannot commit the publication"
	if r.git {
		paths := published_paths(r)
		r.added = true
		_, code, ran := git(r.path, "add", "-A", "--", paths[0], paths[1], paths[2])
		if !ran || code != 0 {return FAILED}
		_, code, ran = git(r.path, "commit", "-q", "-m", strings.concatenate({"Publish ", r.key}))
		if !ran || code != 0 {return FAILED}
	}
	r.committed = true
	if r.git {
		_, code, ran := git(r.path, "rev-parse", "--verify", "HEAD")
		if !ran || code != 0 {return "committed, but the revision cannot be read"}
	}
	return ""
}

// Push only to a filesystem origin. Without an origin the configured registry
// URL is considered under the same rule. Nothing remote is ever contacted.
push :: proc(r: ^Registry, registry_url: string) -> string {
	if !r.git {return ""}
	FAILED :: "committed locally, but the push failed"
	out, code, ran := git(r.path, "remote", "get-url", "--push", "--all", "origin")
	if !ran {return FAILED}
	destination := strings.trim_suffix(out, "\n") if code == 0 else registry_url
	if !publish.is_local_push_destination(destination) {return ""}
	_, code, ran = git(r.path, "push", "-q", "--no-verify", destination, strings.concatenate({"HEAD:refs/heads/", r.branch}))
	if !ran || code != 0 {return FAILED}
	return ""
}

@(private)
remove_own_file :: proc(dir: i32, name: string, ino: u64) -> bool {
	e, found := stat_at(dir, name)
	if found == .Absent {return true}
	return found == .Found && e.ino == ino && posix.unlinkat(posix.FD(dir), cstr(name), {}) == .OK
}

@(private)
remove_own_tree :: proc(dir: i32, name: string, ino: u64) -> bool {
	e, found := stat_at(dir, name)
	if found == .Absent {return true}
	return found == .Found && e.ino == ino && remove_tree(dir, name, 0)
}

// Undo every change of an uncommitted attempt. False means something is left.
rollback :: proc(r: ^Registry) -> (clean: bool) {
	if r.committed || r.root < 0 {return true}
	clean = true
	if r.added {
		paths := published_paths(r)
		_, code, ran := git(r.path, "reset", "-q", "--", paths[0], paths[1], paths[2])
		clean = ran && code == 0
	}
	if r.index_replaced {
		if r.had_index {
			clean = replace_index(r, r.old_index) && clean
		} else {
			clean = posix.unlinkat(posix.FD(r.root), publish.INDEX_FILE, {}) == .OK && clean
		}
	}
	if r.records >= 0 && r.staged_record != 0 {
		name := strings.concatenate({r.key, ".json"}) if r.record_installed else stage_name()
		clean = remove_own_file(r.records, name, r.staged_record) && clean
	}
	if r.packages >= 0 && r.staged_package != 0 {
		name := r.key if r.package_installed else stage_name()
		clean = remove_own_tree(r.packages, name, r.staged_package) && clean
	}
	// Only an empty folder made by this attempt is removed.
	if r.made_packages {posix.unlinkat(posix.FD(r.root), publish.PACKAGES_FOLDER, {.REMOVEDIR})}
	if r.made_records {posix.unlinkat(posix.FD(r.root), publish.RECORDS_FOLDER, {.REMOVEDIR})}
	sync_fd(r.root)
	if r.switched {
		_, code, ran := git(r.path, "checkout", "-q", r.previous, "--")
		clean = ran && code == 0 && clean
		if r.created_branch {
			_, code, ran = git(r.path, "branch", "-q", "-D", r.branch)
			clean = ran && code == 0 && clean
		}
	}
	return
}
