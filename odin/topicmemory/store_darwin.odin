#+build darwin
package topicmemory

import "core:sys/posix"
import wb "../workboard"

@(private) MEMORY_CHILD :: "topic-memory-v1"

@(private)
Image :: struct {
	name, stage: [wb.MAX_TOPIC_SLUG+8]u8,
	fd: i32,
	info: posix.stat_t,
	bytes: string,
	history: History,
}

@(private)
image_names :: proc(image: ^Image, grant: Grant_Request) {
	id := grant.topic
	slug := wb.topic_string(&id)[len(wb.TOPIC_PREFIX):]
	copy(image.name[:], slug)
	copy(image.name[len(slug):], ".img")
	copy(image.stage[:], slug)
	copy(image.stage[len(slug):], ".stage")
}

@(private)
image_current :: proc(s: ^Session, image: ^Image) -> bool {
	now, held: posix.stat_t
	f := named(s.dir, cstring(&image.name[0]), &now)
	if image.fd < 0 {return f == .Missing}
	return f == .None && stat_same(&now, &image.info) &&
	       posix.fstat(posix.FD(image.fd), &held) == .OK && stat_same(&held, &image.info) && no_acl(image.fd)
}

@(private)
lock_memory :: proc(fd: i32, exclusive: bool) -> Failure {
	if flock(fd, (2 if exclusive else 1) | 4) == 0 {return .None}
	return .Busy if sys_errno()^ == EWOULDBLOCK else .IO
}

@(private)
with_memory :: proc(s: ^Session) -> Failure {
	f: Failure
	s.dir, f = open_child(s.root, MEMORY_CHILD, false)
	if f != .None && f != .Missing {return f}
	for i in 0..<len(s.grants) {
		s.images[i].fd = -1
		image_names(&s.images[i], s.grants[i])
	}
	f = use_memory(s)
	for i in 0..<len(s.grants) {
		fd := s.images[i].fd
		if fd >= 0 && posix.close(posix.FD(fd)) != .OK && f == .None {f = .IO}
	}
	if s.dir >= 0 && posix.close(posix.FD(s.dir)) != .OK && f == .None {f = .IO}
	return f
}

@(private)
use_memory :: proc(s: ^Session) -> Failure {
	if s.dir >= 0 {
		id, ok := directory_id(s.dir)
		if !ok || id.device != s.root_id.device {return .Unsafe}
		s.dir_id = id
		if f := lock_memory(s.dir, is_write(s.action)); f != .None {return f}
		remaining := 2 * MAX_IMAGE
		for g, i in s.grants {
			image := &s.images[i]
			f: Failure
			image.fd, f = file_open(s.dir, cstring(&image.name[0]), id, &image.info)
			if f == .Missing {continue}
			if f != .None {return f}
			if image.info.st_size > MAX_IMAGE {return .Corrupt}
			size := int(image.info.st_size)
			if size > remaining {return .Limit}
			remaining -= size
			data, error := make([]u8, size, s.allocator)
			if error != nil {return .Allocation}
			if !transfer(image.fd, data, false) || !image_current(s, image) {return .Unsafe}
			image.bytes = string(data)
			topic := g.topic
			if r := replay_image(image.bytes, s.root_id.device, s.root_id.inode, u64(s.bot),
			                      wb.topic_string(&topic), s.redactor, &image.history, s.allocator); r != .None {return r}
			if len(image.history.changes) > 0 &&
			   image.history.changes[len(image.history.changes)-1].policy > u64(g.revision) {return .Corrupt}
		}
	}
	if !recheck(s) {return .Stale}
	return s.use(s)
}

// Faults are available only through an injected process or adapter.
Publish_Phase :: enum {Before_Rename, After_Rename, Sync}
Publish_Hook :: struct {
	data: rawptr,
	fail: proc(data: rawptr, phase: Publish_Phase) -> bool,
}

@(private)
injected :: proc(hook: Publish_Hook, phase: Publish_Phase) -> bool {
	return hook.fail != nil && hook.fail(hook.data, phase)
}

@(private)
barrier :: proc(s: ^Session, fd: i32, hook: Publish_Hook) -> Failure {
	if injected(hook, .Sync) || !flush_file(fd) || !sync_fd(s.dir) || !sync_fd(s.root) {return .Uncertain}
	return .None
}

@(private)
publish :: proc(s: ^Session, image: ^Image, candidate: string, hook: Publish_Hook) -> Failure {
	if !recheck(s) {return .Stale}
	if s.dir < 0 {
		f: Failure
		s.dir, f = open_child(s.root, MEMORY_CHILD, true)
		if f != .None {return f}
		id, ok := directory_id(s.dir)
		if !ok || id.device != s.root_id.device {return .Unsafe}
		s.dir_id = id
		if f = lock_memory(s.dir, true); f != .None {return f}
		if !recheck(s) {return .Stale}
	}
	stage := cstring(&image.stage[0])
	name := cstring(&image.name[0])
	orphan: posix.stat_t
	old, f := file_open(s.dir, stage, s.dir_id, &orphan)
	if f == .None {
		if posix.close(posix.FD(old)) != .OK {return .IO}
		now: posix.stat_t
		if named(s.dir, stage, &now) != .None || !stat_same(&orphan, &now) {return .Unsafe}
		if posix.unlinkat(posix.FD(s.dir), stage, {}) != .OK {return .IO}
	} else if f != .Missing {return f}
	fd := i32(posix.openat(posix.FD(s.dir), stage, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC},
	                       transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .IO}
	// Pre-rename failures leave only a private redacted stage. A later
	// authorized writer checks and discards it before starting a fresh write.
	staged: posix.stat_t
	ok := posix.fstat(posix.FD(fd), &staged) == .OK && file_private(&staged, s.dir_id) && no_acl(fd) &&
	      write_all(fd, candidate) && flush_file(fd) && posix.fstat(posix.FD(fd), &staged) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if !ok || !closed || injected(hook, .Before_Rename) {return .IO}
	current: posix.stat_t
	if named(s.dir, stage, &current) != .None || !stat_same(&staged, &current) || !recheck(s) {return .Stale}
	if posix.renameat(posix.FD(s.dir), stage, posix.FD(s.dir), name) != .OK {return .IO}
	if injected(hook, .After_Rename) {return .Uncertain}
	installed, inf := file_open(s.dir, name, s.dir_id, &current)
	if inf != .None {return .Uncertain}
	if image.fd >= 0 && posix.close(posix.FD(image.fd)) != .OK {
		image.fd = installed
		return .Uncertain
	}
	image.fd, image.info = installed, current
	if ident(&current) != ident(&staged) || current.st_size != staged.st_size ||
	   barrier(s, installed, hook) != .None || !recheck(s) {return .Uncertain}
	return .None
}
