package x

import "core:crypto/hash"
import "core:mem"
import "core:sys/posix"
import journal "../intentstore"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

@(private)
Saved_Stream_File :: struct {
	env: ^Environment,
	bound: Operation,
	path: string,
	leaf: [256]u8,
	dir, fd: posix.FD,
	identity: Digest_Identity,
	launch: soc.Digest,
	limits: u64,
	size: u64,
}

@(private)
saved_stream_file_prepare :: proc(s: ^Saved_Stream_File, env: ^Environment, command: Command,
                                   launch: soc.Digest, a: mem.Allocator) -> bool {
	s.fd, s.dir = -1, -1
	if env == nil || command.verb != .Read || spec.get(command.id).effect != .Stream ||
	   len(command.create_grants) != 1 || command.create_grants[0] != command.output_path {return false}
	parent, leaf, valid := file_parent(command.output_path)
	if !valid || len(leaf) > 255 {return false}
	core := command
	core.create_grants, core.output_path = nil, ""
	if init_operation(&s.bound, env, core, a) != .Complete {return false}
	s.bound.command = command
	if !invocation_files_bind(&s.bound, s.bound.main.need.limits) || s.bound.file_count != 1 {return false}
	s.env, s.launch, s.path = env, launch, command.output_path
	s.dir = open_file_root(parent)
	if s.dir < 0 {return false}
	identity, checked := digest_fd_identity(s.dir)
	if !checked {return false}
	s.identity = identity
	s.limits = s.bound.main.need.limits.response_bytes
	copy(s.leaf[:], leaf)
	return journal.private_directory(s.dir)
}

@(private)
saved_stream_live :: proc(user: rawptr) -> bool {
	s := cast(^Saved_Stream_File)user
	return local_dispatch_live(s.env)
}

@(private)
saved_stream_sink_current :: proc(s: ^Saved_Stream_File) -> bool {
	if !journal.private_directory(s.dir) || !invocation_files_current(&s.bound) ||
	   sa.revalidate(s.env.account, &s.bound.main) != .Ok {return false}
	parent, _, _ := file_parent(s.path)
	current := open_file_root(parent)
	if current < 0 {return false}
	identity, checked := digest_fd_identity(current)
	closed := posix.close(current) == .OK
	if !closed || !checked || identity != s.identity {return false}
	st: posix.stat_t
	if s.fd < 0 {
		return posix.fstatat(s.dir, cstring(&s.leaf[0]), &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
	}
	held: posix.stat_t
	return journal.private_input_stat(s.fd, &held) &&
	       posix.fstatat(s.dir, cstring(&s.leaf[0]), &st, {.SYMLINK_NOFOLLOW}) == .OK &&
	       st.st_dev == held.st_dev && st.st_ino == held.st_ino
}

@(private)
saved_stream_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	s := cast(^Saved_Stream_File)user
	return request.access == s.bound.main_access && request.launch == s.launch && saved_stream_live(user) &&
	       saved_stream_sink_current(s) &&
	       (s.env.effects.authorize == nil || s.env.effects.authorize(s.env.effects.user, request))
}

@(private)
saved_stream_emit :: proc(user: rawptr, text: string) -> bool {
	s := cast(^Saved_Stream_File)user
	if !saved_stream_live(user) || !saved_stream_sink_current(s) ||
	   u64(len(text))+1 > s.limits-s.size {return false}
	if s.fd < 0 {
		s.fd = posix.openat(s.dir, cstring(&s.leaf[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if s.fd < 0 {return false}
	}
	if !journal.write_all(s.fd, transmute([]u8)text) || !journal.write_all(s.fd, {'\n'}) {return false}
	s.size += u64(len(text))+1
	return true
}

@(private)
saved_stream_wall :: proc(user: rawptr) -> i64 {
	e := (cast(^Saved_Stream_File)user).env.effects
	return e.wall_seconds(e.user) if e.wall_seconds != nil else 0
}

@(private)
saved_stream_close :: proc(s: ^Saved_Stream_File) -> bool {
	closed := invocation_files_close(&s.bound)
	if s.dir >= 0 && posix.close(s.dir) != .OK {closed = false}
	s.dir = -1
	return closed
}

@(private)
saved_stream_binding :: proc(env: ^Environment, command: Command, preview: soc.Digest,
                              a: mem.Allocator) -> (soc.Digest, bool) {
	s: Saved_Stream_File
	defer operation_close(&s.bound)
	if !saved_stream_file_prepare(&s, env, command, {}, a) {
		_ = saved_stream_close(&s)
		return {}, false
	}
	h: hash.Context
	digest_init(&h, "noko.x.saved-stream.binding.v1")
	p := preview
	frame_bytes(&h, p[:])
	frame_bytes(&h, s.bound.main_access.rights[:])
	frame_bytes(&h, s.bound.main_access.generation[:])
	frame(&h, command.output_path)
	id, identified := digest_fd_identity(s.dir)
	frame_number(&h, u64(id.device))
	frame_number(&h, u64(id.inode))
	return finish(&h), saved_stream_close(&s) && identified
}

// The saved host supplies the exact launch and current ticket gate. Frames
// go only to the owner-private, create-once sink. The returned count and
// stop reason can be committed separately by the saved host.
stream_saved_file :: proc(env: ^Environment, command: Command, launch: soc.Digest,
                           backing: mem.Allocator) -> (Stream_Result, bool) {
	if launch == {} {return {}, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s: Saved_Stream_File
	defer operation_close(&s.bound)
	if !saved_stream_file_prepare(&s, env, command, launch, a) {
		_ = saved_stream_close(&s)
		return {}, false
	}
	active := env^
	invocation := Invocation{deadline = active.effects.deadline, sink = {&s, saved_stream_emit}}
	active.invocation = &invocation
	active.effects.user, active.effects.live = &s, saved_stream_live
	active.effects.authorize, active.effects.wall_seconds = saved_stream_authorize, saved_stream_wall
	active.effects.fault = nil
	core := command
	core.create_grants, core.output_path = nil, ""
	code, result := reader_stream_saved(&active, core, launch, a)
	current := saved_stream_sink_current(&s)
	if code == 0 && current && s.fd < 0 {
		s.fd = posix.openat(s.dir, cstring(&s.leaf[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		current = s.fd >= 0 && saved_stream_sink_current(&s)
	}
	synced := true
	if s.fd >= 0 {
		synced = posix.fsync(s.fd) == .OK
		if posix.close(s.fd) != .OK {synced = false}
		if posix.fsync(s.dir) != .OK {synced = false}
	}
	closed := saved_stream_close(&s)
	return result, code == 0 && current && synced && closed
}
