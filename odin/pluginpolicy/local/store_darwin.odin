#+build darwin
// Scoped reads and checked edits of the two policy layers.
//
// Caller directories are resolved first. The private `noko` or `.noko`
// directory and its files are then reached by no-follow descriptors. A commit
// repeats the authority decision, takes an exclusive lock, compares the exact
// expected snapshot and publishes a synced private sibling by rename.
package pluginpolicy_local

import "base:runtime"
import libc "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import policy ".."
import registry "../../pluginregistry/local"

foreign import pp_libc "system:c"

@(default_calling_convention = "c")
foreign pp_libc {
	@(private, link_name = "__error")
	pp_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	pp_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	pp_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "renameatx_np")
	pp_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	pp_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	pp_usleep :: proc(us: libc.uint) -> libc.int ---
}

Error :: enum u8 {
	None,
	Invalid_Root,
	Invalid_Work_Dir,
	Unsafe_Path,
	Aliased_Targets,
	Invalid_Document,
	Invalid_Plugin,
	Invalid_Exec,
	Unsupported_Record,
	Invalid_Rules,
	Invalid_Auto_Install,
	Too_Large,
	Stale,
	Busy,
	IO,
	Uncertain,
	Memory,
	Unsafe_Storage,
	Recovery_Required,
	Invalid_Registry,
	Invalid_Receipt,
}

error_text :: proc(e: Error) -> string {
	switch e {
	case .None:
		return ""
	case .Invalid_Root:
		return "invalid configuration root"
	case .Invalid_Work_Dir:
		return "invalid working directory"
	case .Unsafe_Path:
		return "unsafe configuration path"
	case .Aliased_Targets:
		return "configuration targets alias"
	case .Invalid_Document:
		return "invalid or unsupported configuration"
	case .Invalid_Plugin:
		return "invalid plugin configuration"
	case .Invalid_Exec:
		return "invalid exec configuration"
	case .Unsupported_Record:
		return "unsupported plugin policy record"
	case .Invalid_Rules:
		return "invalid denied_commands"
	case .Invalid_Auto_Install:
		return "invalid auto_install"
	case .Too_Large:
		return "configuration exceeds the size limit"
	case .Stale:
		return "configuration changed, reload and retry"
	case .Busy:
		return "configuration is busy"
	case .IO:
		return "configuration access failed"
	case .Uncertain:
		return "configuration durability is uncertain, reload before retrying"
	case .Memory:
		return "out of memory"
	case .Unsafe_Storage:
		return "unsafe plugin storage"
	case .Recovery_Required:
		return "plugin installation recovery is required"
	case .Invalid_Registry:
		return "invalid plugin registry document"
	case .Invalid_Receipt:
		return "invalid release approval record"
	}
	return "configuration access failed"
}

// Caller selected directories. config_base holds `noko/config.toml`. home is
// read only by release edits, which check the user plugin store below it.
Roots :: struct {
	config_base: string, // absolute XDG root or HOME/.config
	work:        string, // existing project directory
	home:        string, // absolute user home
}

// The expected state of one layer. Release it with destroy_snapshot.
Snapshot :: struct {
	stamp:                 policy.Stamp,
	dir_present:           bool,
	dir_device, dir_inode: u64,
	content:               []u8,
	allocator:             runtime.Allocator,
}

destroy_snapshot :: proc(s: ^Snapshot) {
	delete(s.content, s.allocator)
	s^ = {}
}

MAX_BYTES :: 1024 * 1024

// Publication failures exist only in builds that define PLUGINPOLICY_FAULTS.
FAULTS :: #config(PLUGINPOLICY_FAULTS, false)

Fault :: enum u8 {
	None,
	Write,
	File_Sync,
	Rename,
	Dir_Sync,
	Reopen,
}

when FAULTS {
	@(private)
	fault_next: Fault
	// Runs after staging and before the final revalidation.
	@(private)
	commit_hook: proc()

	inject_fault :: proc(f: Fault) {
		fault_next = f
	}
}

@(private)
fault_hit :: proc(f: Fault) -> bool {
	when FAULTS {
		if fault_next == f {
			fault_next = .None
			return true
		}
	}
	return false
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EEXIST :: 17
@(private)
ENOTDIR :: 20
@(private)
EWOULDBLOCK :: 35
@(private)
ELOOP :: 62
@(private)
RENAME_EXCL :: 4
@(private)
TYPE_MASK :: 0o170000
@(private)
TYPE_DIR :: 0o040000
@(private)
TYPE_FILE :: 0o100000
@(private)
PATH_CAP :: 1024

@(private)
CONFIG_NAME: cstring = "config.toml"
@(private)
LOCK_NAME: cstring = ".plugin-config.lock"
@(private)
Path :: struct {
	buf: [PATH_CAP + 1]u8,
	n:   int,
}

@(private)
path_text :: proc(p: ^Path) -> string {
	return string(p.buf[:p.n])
}

@(private)
path_add :: proc(p: ^Path, text: string) -> bool {
	if p.n + len(text) > PATH_CAP {return false}
	p.n += copy(p.buf[p.n:], text)
	p.buf[p.n] = 0
	return true
}

// Lexical admission shared by caller directories.
@(private)
clean_input :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > PATH_CAP {return false}
	start := 0
	for i in 0 ..= len(text) {
		if i < len(text) {
			if text[i] == 0 || text[i] == '\\' {return false}
			if text[i] != '/' {continue}
		}
		if text[start:i] == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
real_path :: proc(text: string, out: ^Path) -> (ok: bool, missing: bool) {
	input: Path
	if !path_add(&input, text) {return false, false}
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(cstring(&input.buf[0]), raw_data(resolved[:]))
	if got == nil {return false, pp_errno()^ == ENOENT}
	out.n = 0
	return path_add(out, string(got)), false
}

// Resolve the deepest existing ancestor and keep the missing tail lexically.
@(private)
resolve_base :: proc(text: string, out: ^Path) -> Error {
	if !clean_input(text) || text[0] != '/' {return .Invalid_Root}
	end := len(text)
	for {
		ok, missing := real_path(end == 0 ? "/" : text[:end], out)
		if ok {break}
		if !missing || end == 0 {return .Invalid_Root}
		for end > 0 && text[end - 1] != '/' {end -= 1}
		for end > 0 && text[end - 1] == '/' {end -= 1}
	}
	start := end
	for i in end ..= len(text) {
		if i < len(text) && text[i] != '/' {continue}
		part := text[start:i]
		start = i + 1
		if part == "" || part == "." {continue}
		if path_text(out) != "/" && !path_add(out, "/") {return .Invalid_Root}
		if !path_add(out, part) {return .Invalid_Root}
	}
	return .None
}

@(private)
resolve_work :: proc(text: string, out: ^Path) -> Error {
	if !clean_input(text) {return .Invalid_Work_Dir}
	if ok, _ := real_path(text, out); !ok {return .Invalid_Work_Dir}
	s: posix.stat_t
	if posix.stat(cstring(&out.buf[0]), &s) != .OK {return .Invalid_Work_Dir}
	if u32(transmute(posix._mode_t)s.st_mode) & TYPE_MASK != TYPE_DIR {return .Invalid_Work_Dir}
	return .None
}

// An existing directory named by the caller. Creates nothing.
check_work_dir :: proc(work: string) -> Error {
	p: Path
	return resolve_work(work, &p)
}

// The private directory of one layer.
@(private)
layer_dir :: proc(roots: Roots, scope: policy.Scope, out: ^Path) -> Error {
	if scope == .User {
		resolve_base(roots.config_base, out) or_return
	} else {
		resolve_work(roots.work, out) or_return
	}
	if path_text(out) != "/" && !path_add(out, "/") {return .Invalid_Root}
	if !path_add(out, scope == .User ? "noko" : ".noko") {return .Invalid_Root}
	return .None
}

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta {
		device = u64(u32(s.st_dev)),
		inode = u64(s.st_ino),
		links = u64(s.st_nlink),
		size = u64(max(s.st_size, 0)),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
	}
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return meta_of(s), true
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {return meta_of(s), true, true}
	return {}, false, pp_errno()^ == ENOENT
}

@(private)
acl_free_fd :: proc(fd: i32) -> bool {
	acl := pp_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		pp_acl_free(acl)
		return false
	}
	return pp_errno()^ == ENOENT
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
dir_private :: proc(fd: i32) -> bool {
	m, ok := fd_meta(fd)
	return ok && m.mode & TYPE_MASK == TYPE_DIR && m.mode & 0o077 == 0 && m.uid == u32(posix.geteuid()) && acl_free_fd(fd)
}

// A private single-link regular file of the caller, at most mode 0600.
@(private)
file_private :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || m.mode & TYPE_MASK != TYPE_FILE || m.mode & 0o7777 & ~u32(0o600) != 0 {return {}, false}
	if m.links != 1 || m.uid != u32(posix.geteuid()) || !acl_free_fd(fd) {return {}, false}
	return m, true
}

// Walk a resolved path from "/" without following links. With create, missing
// components become private directories. fd is -1 when the path is absent.
@(private)
open_dir :: proc(path: ^Path, create: bool) -> (fd: i32, err: Error) {
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if cur < 0 {return -1, .IO}
	keep := false
	defer if !keep {close_fd(cur)}
	text := path_text(path)
	start := 1
	for start < len(text) {
		end := start
		for end < len(text) && text[end] != '/' {end += 1}
		name: Path
		if !path_add(&name, text[start:end]) {return -1, .Unsafe_Path}
		cname := cstring(&name.buf[0])
		next := i32(posix.openat(posix.FD(cur), cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if next < 0 && pp_errno()^ == ENOENT {
			if !create {return -1, .None}
			made := posix.mkdirat(posix.FD(cur), cname, transmute(posix.mode_t)u16(0o700)) == .OK
			if !made && pp_errno()^ != EEXIST {return -1, .IO}
			if made && posix.fsync(posix.FD(cur)) != .OK {return -1, .IO}
			next = i32(posix.openat(posix.FD(cur), cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		}
		if next < 0 {
			e := pp_errno()^
			return -1, e == ELOOP || e == ENOTDIR ? .Unsafe_Path : .IO
		}
		close_fd(cur)
		cur = next
		start = end + 1
	}
	keep = true
	return cur, .None
}

// Read the layer file under an open directory. Only absence means empty.
@(private)
read_layer :: proc(dir: i32, a: runtime.Allocator) -> (s: Snapshot, err: Error) {
	s.allocator = a
	if dir < 0 {return}
	dm, dok := fd_meta(dir)
	if !dok {return s, .IO}
	s.dir_present = true
	s.dir_device, s.dir_inode = dm.device, dm.inode
	_, found, ok := named_meta(dir, CONFIG_NAME)
	if !ok {return s, .IO}
	if !found {return}
	if !dir_private(dir) {return s, .Unsafe_Path}
	fd := i32(posix.openat(posix.FD(dir), CONFIG_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return s, .Unsafe_Path}
	defer close_fd(fd)
	// Reads before the lock can meet a concurrent atomic replacement.
	if opened, known := fd_meta(fd); known && opened.links == 0 {return s, .Stale}
	m, private := file_private(fd)
	if !private || m.device != dm.device {return s, .Unsafe_Path}
	if m.size > MAX_BYTES {return s, .Too_Large}
	buf, alloc_err := make([]u8, int(m.size) + 1, a)
	if alloc_err != nil {return s, .Memory}
	defer if err != .None {delete(buf, a)}
	done := 0
	for done < len(buf) {
		want: int = len(buf) - done
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 {
			if pp_errno()^ == EINTR {continue}
			return s, .IO
		}
		if n == 0 {break}
		done += int(n)
	}
	named, still, nok := named_meta(dir, CONFIG_NAME)
	if !nok || !still {return s, .Unsafe_Path}
	if named.inode != m.inode {return s, .Stale}
	if done != int(m.size) || named.size != m.size {return s, .Unsafe_Path}
	s.content = buf
	s.stamp = {true, m.device, m.inode, string(buf[:done])}
	return
}

// Refuse when both layers name one directory, by spelling or by identity.
@(private)
distinct_targets :: proc(target: ^Path, target_fd: i32, other: ^Path) -> Error {
	if path_text(target) == path_text(other) {return .Aliased_Targets}
	fd := open_dir(other, false) or_return
	defer close_fd(fd)
	if fd < 0 || target_fd < 0 {return .None}
	a, aok := fd_meta(target_fd)
	b, bok := fd_meta(fd)
	if !aok || !bok {return .IO}
	if a.device == b.device && a.inode == b.inode {return .Aliased_Targets}
	return .None
}

@(private)
other_scope :: proc(scope: policy.Scope) -> policy.Scope {
	return scope == .User ? .Project : .User
}

// Read the expected state of the selected layer. Creates nothing.
prepare :: proc(roots: Roots, scope: policy.Scope, allocator: runtime.Allocator) -> (s: Snapshot, err: Error) {
	target, other: Path
	layer_dir(roots, scope, &target) or_return
	layer_dir(roots, other_scope(scope), &other) or_return
	dir := open_dir(&target, false) or_return
	defer close_fd(dir)
	distinct_targets(&target, dir, &other) or_return
	return read_layer(dir, allocator)
}

@(private)
load :: proc(roots: Roots, scope: policy.Scope, a: runtime.Allocator) -> (doc: ^Table, err: Error) {
	s := prepare(roots, scope, a) or_return
	defer destroy_snapshot(&s)
	return parse_document(s.stamp.content, a)
}

// All three policy values borrow their documents through the callback.
Inspect_Intent :: proc(user: rawptr, user_settings, project_settings, merged: policy.Settings) -> Error

inspect_intent :: proc(roots: Roots, allocator: runtime.Allocator, user: rawptr, use: Inspect_Intent, rendered: ^string = nil) -> Error {
	user_doc := load(roots, .User, allocator) or_return
	defer destroy_table(user_doc, allocator)
	project := load(roots, .Project, allocator) or_return
	defer destroy_table(project, allocator)
	mine := extract(user_doc, allocator) or_return
	defer policy.destroy_settings(&mine, allocator)
	theirs := extract(project, allocator) or_return
	defer policy.destroy_settings(&theirs, allocator)
	merged, merge_err := policy.merge(mine, theirs, allocator)
	if merge_err != nil {return .Memory}
	defer policy.destroy_settings(&merged, allocator)
	if use != nil {use(user, mine, theirs, merged) or_return}
	if rendered == nil {return .None}
	store(user_doc, merged, allocator) or_return
	out := render_document(user_doc, allocator) or_return
	defer delete(out)
	if _, append_err := append(&out, '\n'); append_err != nil {return .Memory}
	copied, clone_err := strings.clone(string(out[:]), allocator)
	if clone_err != nil {return .Memory}
	rendered^ = copied
	return .None
}

// The caller owns the merged TOML text. Nothing on disk changes.
show :: proc(roots: Roots, allocator: runtime.Allocator) -> (text: string, err: Error) {
	err = inspect_intent(roots, allocator, nil, nil, &text)
	return
}

@(private)
lock_dir :: proc(dir: i32) -> (fd: i32, err: Error) {
	h := i32(posix.openat(posix.FD(dir), LOCK_NAME, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if h < 0 {return -1, .Unsafe_Path}
	keep := false
	defer if !keep {close_fd(h)}
	if _, private := file_private(h); !private {return -1, .Unsafe_Path}
	for _ in 0 ..< 400 {
		if pp_flock(h, 2 | 4) == 0 { 	// LOCK_EX | LOCK_NB
			keep = true
			return h, .None
		}
		e := pp_errno()^
		if e == EINTR {continue}
		if e != EWOULDBLOCK {return -1, .IO}
		pp_usleep(5000)
	}
	return -1, .Busy
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		want: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n < 0 {
			if pp_errno()^ == EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}

// The directory and file named now are still the expected ones.
@(private)
unchanged :: proc(path: ^Path, dir: i32, expected: Snapshot, a: runtime.Allocator) -> Error {
	again := open_dir(path, false) or_return
	defer close_fd(again)
	if again < 0 {return .Stale}
	held, hok := fd_meta(dir)
	named, nok := fd_meta(again)
	if !hok || !nok {return .IO}
	if held.inode != named.inode || held.device != named.device {return .Stale}
	if expected.dir_present && (held.inode != expected.dir_inode || held.device != expected.dir_device) {return .Stale}
	current := read_layer(dir, a) or_return
	defer destroy_snapshot(&current)
	return policy.stale(expected.stamp, current.stamp) ? .Stale : .None
}

// Complete private sibling, sync, recheck, rename, directory sync. The lock
// makes the fixed staging name exclusive among cooperating writers. A grant
// passes its held evidence, and verify rereads the published bytes.
@(private)
publish :: proc(
	path: ^Path,
	dir: i32,
	data: []u8,
	expected: Snapshot,
	a: runtime.Allocator,
	held: registry.Held = nil,
	verify := false,
) -> Error {
	// A leftover from an interrupted writer is never adopted or removed.
	stage: Path
	fd: i32 = -1
	for attempt in 0 ..< 64 {
		stage = {}
		stage.n = len(fmt.bprintf(stage.buf[:PATH_CAP], ".plugin-config.stage.%d.%d", int(posix.getpid()), attempt))
		fd = i32(posix.openat(posix.FD(dir), cstring(&stage.buf[0]), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 || pp_errno()^ != EEXIST {break}
	}
	if fd < 0 {return .IO}
	defer close_fd(fd)
	stage_name := cstring(&stage.buf[0])
	published := false
	defer if !published {_ = posix.unlinkat(posix.FD(dir), stage_name, {})}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .IO}
	if _, private := file_private(fd); !private {return .Unsafe_Path}
	if fault_hit(.Write) {
		_ = write_all(fd, data[:len(data) / 2])
		return .IO
	}
	if !write_all(fd, data) {return .IO}
	// F_FULLFSYNC is required. A filesystem without it is refused.
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {
		return .IO
	}
	when FAULTS {
		if commit_hook != nil {commit_hook()}
	}
	unchanged(path, dir, expected, a) or_return
	if held != nil {
		same, status := registry.still_proven(held)
		if status != .Ok {return storage_error(status)}
		if !same {return .Stale}
	}
	if fault_hit(.Rename) {return .IO}
	if !expected.stamp.present && policy.MUTANT != "accept_stale" {
		if pp_renameatx(dir, stage_name, dir, CONFIG_NAME, RENAME_EXCL) != 0 {
			return pp_errno()^ == EEXIST ? .Stale : .IO
		}
	} else if posix.renameat(posix.FD(dir), stage_name,posix.FD(dir), CONFIG_NAME) != .OK {
		return .IO
	}
	published = true
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(dir)) != .OK {return .Uncertain}
	if verify {
		current, read_err := read_layer(dir, a)
		defer destroy_snapshot(&current)
		if fault_hit(.Reopen) || read_err != .None || current.stamp.content != string(data) {return .Uncertain}
	}
	return .None
}

// Apply one edit against the expected snapshot. The authority decision is made
// here from the request itself, so no caller flag can widen it. A refusal
// touches nothing.
commit :: proc(roots: Roots, request: policy.Request, expected: Snapshot, allocator: runtime.Allocator) -> (refusal: policy.Refusal, err: Error) {
	refusal = policy.admit(request)
	if refusal != .None {return}
	if request.op == .Show || request.op == .Config_Dir {return .Usage, .None}
	if policy.release_edit(request) {return commit_release(roots, request, expected, allocator)}
	target, other: Path
	layer_dir(roots, request.scope, &target) or_return
	layer_dir(roots, other_scope(request.scope), &other) or_return
	if path_text(&target) == path_text(&other) {return .None, .Aliased_Targets}
	dir := open_dir(&target, true) or_return
	defer close_fd(dir)
	if !dir_private(dir) {return .None, .Unsafe_Path}
	distinct_targets(&target, dir, &other) or_return
	lock := lock_dir(dir) or_return
	defer close_fd(lock)
	unchanged(&target, dir, expected, allocator) or_return
	current := read_layer(dir, allocator) or_return
	defer destroy_snapshot(&current)
	doc := parse_document(current.stamp.content, allocator) or_return
	defer destroy_table(doc, allocator)
	before := extract(doc, allocator) or_return
	defer policy.destroy_settings(&before, allocator)
	after, apply_err := policy.apply(before, request, allocator)
	if apply_err != nil {return .None, .Memory}
	defer policy.destroy_settings(&after, allocator)
	// The new list borrows document strings, so store copies before freeing.
	store(doc, after, allocator) or_return
	data := render_document(doc, allocator) or_return
	defer delete(data)
	if len(data) > MAX_BYTES {return .None, .Too_Large}
	return .None, publish(&target, dir, data[:], expected, allocator)
}
