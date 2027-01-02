package connector_googledocs

import "core:mem"
import "core:strings"
import "core:sys/posix"
import files "../intentstore"
import review "../productivityreview"
import transport "../transport"

@(private)
Path_Handle :: struct {
	dir: posix.FD,
	path: string, // borrowed from the verified plan
	leaf: [256]u8,
	parent: File_Identity,
	open: bool,
}

Saved_Input :: struct {
	path: Path_Handle,
	file: posix.FD,
	open: bool,
	before: posix.stat_t,
	identity: Input_Identity,
	bytes: []u8,
	allocator: mem.Allocator,
}

Saved_Sink :: struct {
	path: Path_Handle,
	old: posix.FD,
	replacing, open: bool,
	spec: Sink,
}

foreign import libc "system:c"

foreign libc {
	@(private, link_name = "flock")
	saved_flock :: proc "c" (fd: posix.FD, operation: i32) -> i32 ---
}

@(private)
file_identity :: proc(stat: ^posix.stat_t) -> File_Identity {
	return {u64(stat.st_dev), u64(stat.st_ino), u64(stat.st_uid)}
}

@(private)
fd_identity :: proc(fd: posix.FD) -> File_Identity {
	stat: posix.stat_t
	if posix.fstat(fd, &stat) != .OK {return {}}
	return file_identity(&stat)
}

@(private)
canonical_fd :: proc(fd: posix.FD, expected: string) -> bool {
	path: [1024]u8
	get_path := transmute(posix.FCNTL_Cmd)i32(50) // Darwin F_GETPATH
	if posix.fcntl(fd, get_path, rawptr(&path[0])) != 0 {return false}
	return string(cstring(&path[0])) == expected
}

@(private)
directory_safe :: proc(fd: posix.FD) -> bool {
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISDIR(info.st_mode) ||
	   (info.st_uid != 0 && info.st_uid != posix.geteuid()) || !files.no_extended_acl(fd) {return false}
	mode := u32(transmute(posix._mode_t)info.st_mode)
	return mode & 0o022 == 0 || info.st_uid == 0 && mode & 0o1000 != 0
}

@(private)
file_safe :: proc(fd: posix.FD, info: ^posix.stat_t) -> bool {
	return posix.fstat(fd, info) == .OK && posix.S_ISREG(info.st_mode) &&
	       info.st_uid == posix.geteuid() && info.st_nlink == 1 &&
	       u32(transmute(posix._mode_t)info.st_mode) & 0o022 == 0 && files.no_extended_acl(fd)
}

@(private)
path_live :: proc(live: transport.Live_Admission) -> bool {
	return live.allowed != nil && live.allowed(live.ctx)
}

@(private)
path_close :: proc(p: ^Path_Handle) -> bool {
	ok := !p.open || posix.close(p.dir) == .OK
	p^ = {}
	return ok
}

@(private)
open_parent :: proc(path: string, live: transport.Live_Admission) -> (Path_Handle, bool) {
	if !saved_path_valid(path) || !path_live(live) {return {}, false}
	dir := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return {}, false}
	p := Path_Handle{dir = dir, path = path, open = true}
	published := false
	defer if !published {_ = path_close(&p)}
	if !directory_safe(dir) {return {}, false}
	rest := path[1:]
	for {
		if !path_live(live) {return {}, false}
		slash := strings.index_byte(rest, '/')
		if slash < 0 {break}
		name: [256]u8
		copy(name[:], rest[:slash])
		next := posix.openat(p.dir, cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next < 0 {return {}, false}
		closed := posix.close(p.dir) == .OK
		p.dir = next
		if !closed || !directory_safe(next) {return {}, false}
		rest = rest[slash+1:]
	}
	p.parent = fd_identity(p.dir)
	end := max(1, len(path) - len(rest) - 1)
	parent_info: posix.stat_t
	if p.parent.inode == 0 || p.parent.owner != u64(posix.geteuid()) ||
	   posix.fstat(p.dir, &parent_info) != .OK || u32(transmute(posix._mode_t)parent_info.st_mode) & 0o022 != 0 ||
	   !canonical_fd(p.dir, path[:end]) {return {}, false}
	copy(p.leaf[:], rest)
	published = true
	return p, true
}

@(private)
parent_linked :: proc(p: ^Path_Handle, live: transport.Live_Admission) -> bool {
	if !p.open || !path_live(live) {return false}
	current, ok := open_parent(p.path, live)
	if !ok {return false}
	same := current.parent == p.parent && fd_identity(p.dir) == p.parent
	return path_close(&current) && same
}

@(private)
same_file :: proc(a, b: ^posix.stat_t) -> bool {
	return file_identity(a) == file_identity(b) && a.st_size == b.st_size &&
	       a.st_mode == b.st_mode && a.st_nlink == b.st_nlink &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

saved_input_live :: proc(h: ^Saved_Input, live: transport.Live_Admission) -> bool {
	if h == nil || !h.open || !parent_linked(&h.path, live) {return false}
	held, named: posix.stat_t
	return file_safe(h.file, &held) && canonical_fd(h.file, h.path.path) &&
	       posix.fstatat(h.path.dir, cstring(&h.path.leaf[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       same_file(&held, &named) && same_file(&held, &h.before) && path_live(live)
}

// read_grant must be exactly the declared path. A successful handle owns both
// descriptors and the one exact input buffer until saved_input_close.
saved_input_open :: proc(path, read_grant, sha256: string, limit: u64, live: transport.Live_Admission,
                         allocator: mem.Allocator) -> (Saved_Input, Status) {
	if path == "" || path != read_grant || limit == 0 || limit > MAX_BYTES_CAP || len(sha256) != 64 {
		return {}, .Admission_Denied
	}
	expected: review.Digest
	if !review.hex_decode(sha256, expected[:]) {return {}, .Invalid_Argument}
	p, ok := open_parent(path, live)
	if !ok {return {}, .Admission_Denied}
	h := Saved_Input{path = p, allocator = allocator}
	published := false
	defer if !published {_ = saved_input_close(&h)}
	if !path_live(live) {return {}, .Cancelled}
	h.file = posix.openat(p.dir, cstring(&p.leaf[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if h.file < 0 {return {}, .Admission_Denied}
	h.open = true
	if !file_safe(h.file, &h.before) || h.before.st_size <= 0 || !saved_input_live(&h, live) {
		return {}, .Admission_Denied
	}
	if u64(h.before.st_size) > limit {return {}, .Input_Too_Large}
	buffer, err := make([]u8, int(h.before.st_size), allocator)
	if err != nil {return {}, .Memory}
	h.bytes = buffer
	// lifetime: the read callback borrows live through read_exact only.
	admission := live
	source := transport.Source{
		data = &admission,
		read = proc(data: rawptr, fd: i32, into: []u8) -> int {
			if !path_live((^transport.Live_Admission)(data)^) {posix.errno(.ECANCELED); return -1}
			return int(posix.read(posix.FD(fd), raw_data(into), uint(min(len(into), 64 * 1024))))
		},
	}
	if transport.read_exact(i32(h.file), h.bytes, source) != .Ok ||
	   !review.equal(expected, review.digest(h.bytes)) || !saved_input_live(&h, live) {return {}, .Admission_Denied}
	h.identity = {file_identity(&h.before), h.path.parent}
	published = true
	return h, .Ok
}

saved_input_bytes :: proc(h: ^Saved_Input) -> ([]u8, Input_Identity) {
	if h == nil || !h.open {return nil, {}}
	return h.bytes, h.identity
}

saved_input_close :: proc(h: ^Saved_Input) -> bool {
	if h == nil {return true}
	closed := !h.open || posix.close(h.file) == .OK
	parent := path_close(&h.path)
	mem.zero_explicit(raw_data(h.bytes), len(h.bytes))
	delete(h.bytes, h.allocator)
	h^ = {}
	return closed && parent
}

saved_sink_open :: proc(path, create_grant, overwrite_grant: string, replace: bool, live: transport.Live_Admission) -> (Saved_Sink, Status) {
	if path == "" || path != create_grant || ((!replace && overwrite_grant != "") || (replace && overwrite_grant != path)) {
		return {}, .Admission_Denied
	}
	p, ok := open_parent(path, live)
	if !ok {return {}, .Admission_Denied}
	h := Saved_Sink{path = p, open = true, spec = {path = path, parent = p.parent, replace = replace}}
	published := false
	defer if !published {_ = saved_sink_close(&h)}
	if !files.private_directory(p.dir) || !path_live(live) {return {}, .Admission_Denied}
	// Hold the owner-only parent lock from target inspection to publication.
	if saved_flock(p.dir, 2 | 4) != 0 {return {}, .Admission_Denied} // LOCK_EX | LOCK_NB
	if replace {
		h.old = posix.openat(p.dir, cstring(&p.leaf[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if h.old < 0 {return {}, .Admission_Denied}
		h.replacing = true
		info: posix.stat_t
		if !file_safe(h.old, &info) || !canonical_fd(h.old, path) {return {}, .Admission_Denied}
		h.spec.previous = file_identity(&info)
	}
	if !saved_sink_live(&h, h.spec, live) {return {}, .Output_Exists}
	published = true
	return h, .Ok
}

saved_sink_description :: proc(h: ^Saved_Sink) -> Sink {
	return h.spec if h != nil && h.open else {}
}

saved_sink_parent :: proc(path, create_grant: string, live: transport.Live_Admission) -> (File_Identity, bool) {
	if path == "" || path != create_grant {return {}, false}
	p, ok := open_parent(path, live)
	if !ok {return {}, false}
	id := p.parent
	private := files.private_directory(p.dir) && p.parent.inode != 0 && parent_linked(&p, live)
	closed := path_close(&p)
	if !private || !closed {return {}, false}
	return id, true
}

saved_sink_live :: proc(h: ^Saved_Sink, sink: Sink, live: transport.Live_Admission) -> bool {
	if h == nil || !h.open || sink != h.spec || !parent_linked(&h.path, live) ||
	   !files.private_directory(h.path.dir) {return false}
	current: posix.stat_t
	rc := posix.fstatat(h.path.dir, cstring(&h.path.leaf[0]), &current, {.SYMLINK_NOFOLLOW})
	if !sink.replace {return rc != .OK && posix.errno() == .ENOENT}
	old: posix.stat_t
	return h.replacing && rc == .OK && file_safe(h.old, &old) && canonical_fd(h.old, sink.path) &&
	       same_file(&old, &current) && file_identity(&old) == sink.previous && path_live(live)
}

saved_sink_close :: proc(h: ^Saved_Sink) -> bool {
	if h == nil {return true}
	closed := !h.replacing || posix.close(h.old) == .OK
	parent := path_close(&h.path)
	h^ = {}
	return closed && parent
}

@(private)
Sink_Publication :: struct {
	handle: ^Saved_Sink,
	store: ^review.Store,
	subject: review.Subject,
	physical: review.Physical,
	claim: review.Sink_Claim,
	live: transport.Live_Admission,
}

@(private)
sink_stage_live :: proc(ctx: rawptr, fd: i32) -> bool {
	p := (^Sink_Publication)(ctx)
	return fd_identity(posix.FD(fd)) == p.handle.spec.parent && review.linked(p.store) &&
	       saved_sink_live(p.handle, p.handle.spec, p.live)
}

@(private)
sink_before_publish :: proc(ctx: rawptr, fd: i32) -> bool {
	if !sink_stage_live(ctx, fd) {return false}
	p := (^Sink_Publication)(ctx)
	claim, ok := review.claim_sink(p.store, p.subject, p.physical)
	if !ok {return false}
	p.claim = claim
	return sink_stage_live(ctx, fd)
}

saved_sink_commit :: proc(h: ^Saved_Sink, sink: Sink, bytes: []u8, store: ^review.Store, subject: review.Subject,
                          physical: review.Physical, live: transport.Live_Admission, probe: transport.Save_Probe = {}) -> transport.Save_Result {
	if !saved_sink_live(h, sink, live) || !review.linked(store) || u64(len(bytes)) > MAX_BYTES_CAP {return .Failed}
	// lifetime: state borrows all owners through the synchronous save.
	state := Sink_Publication{handle = h, store = store, subject = subject, physical = physical, live = live}
	result := transport.save_bytes_at(h.path.dir, string(cstring(&h.path.leaf[0])), bytes, sink.replace,
	                                  {&state, sink_stage_live}, {&state, sink_before_publish}, probe)
	if result != .Ok {return result}
	if !review.finish_sink(store, subject, state.claim, u64(len(bytes)), review.digest(bytes)) {return .Unsynced}
	return .Ok
}
