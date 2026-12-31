// Standalone child for the private, offline submission primitive trial.
package main

import "base:runtime"
import "core:c"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import store "../../../../odin/connectors/intentstore"

CANDIDATE :: #config(X_LOCK_CANDIDATE, false)

foreign import libsystem "system:System"
Checkpoint :: proc "c" (user: rawptr, stage, fd, error: c.int)
Boundary :: proc "c" (callback: Checkpoint, user: rawptr, dir: posix.FD, leaf: cstring, stage: c.int)
foreign libsystem {
	sandbox_init_with_parameters :: proc "c" (profile: cstring, flags: u64, params: ^cstring, error: ^cstring) -> c.int ---
	dlsym :: proc "c" (handle: rawptr, name: cstring) -> rawptr ---
}

Stage :: enum u8 {Ready, Start, Outcome, Finish, Cleanup, Gap, Resume}
Frame :: struct {
	magic: [8]u8,
	nonce, invocation: [32]u8,
	challenge: [16]u8,
	role: u8,
	stage: Stage,
	candidate, audited: u8,
	result, error: i32,
	reserved: u32,
	device, inode: u64,
}
#assert(size_of(Frame) == 120)

Child :: struct {
	dir, input, output, event, ticket: posix.FD,
	deadline: time.Tick,
	base: Frame,
	keys: [Stage][16]u8,
	gap: c.int,
	gap_seen, gap_ok: bool,
}

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	args := os.args
	if len(args) != 14 {return 10}
	child := Child{deadline = time.tick_add(time.tick_now(), 10 * time.Second)}
	fds := [?]^posix.FD{&child.dir, &child.input, &child.output, &child.event, &child.ticket}
	count := 3
	when store.RACE_AUDIT {count = 5}
	for i in 0 ..< count {
		fd, ok := strconv.parse_u64(args[i + 1], 10)
		if !ok || fd < 3 || fd > u64(max(c.int)) {return 11}
		fds[i]^ = posix.FD(fd)
		for j in 0 ..< i {
			if fds[j]^ == fds[i]^ {return 11}
		}
	}
	if count == 3 && (args[4] != "-" || args[5] != "-") {return 11}

	// All accepted inherited descriptors have a single owner from this point.
	code := configure_and_call(&child, args)
	for fd in fds {
		if fd^ != 0 && posix.close(fd^) != .OK && code == 0 {code = 12}
	}
	return code
}

configure_and_call :: proc(child: ^Child, args: []string) -> int {
	role, role_ok := strconv.parse_u64(args[6], 10)
	gap, gap_ok := strconv.parse_u64(args[7], 10)
	device, device_ok := strconv.parse_u64(args[8], 10)
	inode, inode_ok := strconv.parse_u64(args[9], 10)
	if !role_ok || role < 1 || role > 2 || !gap_ok || gap > 2 ||
	   !device_ok || device > u64(max(u32)) || !inode_ok || inode == 0 {return 13}
	child.gap = c.int(gap)
	child.base = {magic = {'N','X','L','O','C','K','0','1'}, role = u8(role),
		candidate = u8(CANDIDATE), audited = u8(store.RACE_AUDIT)}
	if !decode_hex(args[10], child.base.nonce[:]) ||
	   !decode_hex(args[11], child.base.invocation[:]) ||
	   len(args[12]) != 2 * 16 * len(child.keys) {return 13}
	if child.base.nonce == {} || child.base.invocation == {} {return 13}
	for stage in Stage {
		offset := 32 * int(stage)
		if !decode_hex(args[12][offset:offset+32], child.keys[stage][:]) ||
		   child.keys[stage] == {} {return 13}
		for earlier in 0 ..< int(stage) {
			if child.keys[stage] == child.keys[Stage(earlier)] {return 13}
		}
	}

	leaf: [45]u8
	if len(args[13]) != 32 {return 13}
	intent: [16]u8
	if !decode_hex(args[13], intent[:]) || intent == {} {return 13}
	copy(leaf[:], "social-v1-")
	copy(leaf[10:], args[13])
	copy(leaf[42:], "-7")
	name := cstring(&leaf[0])
	info: posix.stat_t
	if !descriptor(child.dir, {}, 0o040000, &info) || u64(u32(info.st_dev)) != device ||
	   u64(info.st_ino) != inode {return 14}
	dir_mode := u32(transmute(posix._mode_t)info.st_mode)
	if dir_mode != 0o040700 && dir_mode != 0o040755 {return 14}
	input, output: posix.stat_t
	if !descriptor(child.input, {}, 0o010000, &input) ||
	   !descriptor(child.output, {.WRONLY}, 0o010000, &output) ||
	   (input.st_ino != 0 && input.st_dev == output.st_dev && input.st_ino == output.st_ino) {
		return 14
	}
	// Nonblocking pipes are supplied by the parent. A lost reader yields EPIPE.
	if !nonblocking(child.input) || !nonblocking(child.output) ||
	   posix.fcntl(child.output, posix.FCNTL_Cmd(73), c.int(1)) != 0 {return 14}

	#assert(ODIN_OS == .Darwin)
	boundary: Boundary
	if child.gap != 0 {
		if !CANDIDATE || !store.RACE_AUDIT {return 15}
		symbol := dlsym(rawptr(uintptr(max(uintptr) - 1)), "x_lockprobe_boundary") // RTLD_DEFAULT
		if symbol == nil {return 15}
		boundary = cast(Boundary)symbol
	}

	when store.RACE_AUDIT {
		mapping: Mapping
		if !map_audit(child, device, inode, &mapping) {
			return 16 if unmap_audit(&mapping) else 18
		}
	}

	code := 17
	if confine(device, inode) {
		code = exchange(child, name, boundary)
	}
	when store.RACE_AUDIT {
		if !unmap_audit(&mapping) && code == 0 {code = 18}
	}
	if code != 0 {return code}

	// Cleanup is acknowledged only after release, sealing, unmap and closing
	// all capabilities except the outgoing pipe itself.
	closed := true
	fds := [?]^posix.FD{&child.dir, &child.input, &child.event, &child.ticket}
	for fd in fds {
		if fd^ != 0 {
			if posix.close(fd^) != .OK {closed = false}
			fd^ = 0
		}
	}
	if !send(child, .Cleanup, 0 if closed else -1) {return 19}
	return 0 if closed else 12
}

descriptor :: proc(fd: posix.FD, access: posix.O_Flags, kind: u32, info: ^posix.stat_t) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	return flags >= 0 && transmute(posix.O_Flags)i32(flags) & posix.O_ACCMODE == access &&
		.APPEND not_in transmute(posix.O_Flags)i32(flags) &&
		posix.fstat(fd, info) == .OK && info.st_uid == posix.geteuid() &&
		u32(transmute(posix._mode_t)info.st_mode) & 0o170000 == kind
}

nonblocking :: proc(fd: posix.FD) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	return flags >= 0 && .NONBLOCK in transmute(posix.O_Flags)i32(flags)
}

decode_hex :: proc(value: string, buffer: []u8) -> bool {
	if len(value) != 2 * len(buffer) {return false}
	for &byte, i in buffer {
		byte = 0
		for digit in value[2*i:2*i+2] {
			byte <<= 4
			switch digit {
			case '0'..='9': byte |= u8(digit - '0')
			case 'a'..='f': byte |= u8(digit - 'a' + 10)
			case: return false
			}
		}
	}
	return true
}

exchange :: proc(child: ^Child, name: cstring, boundary: Boundary) -> int {
	if !empty(child^) || !send(child, .Ready) || !receive(child, .Start) {return 20}
	if boundary != nil {
		// lifetime: the hook borrows child and name only during the synchronous lock call.
		boundary(checkpoint, child, child.dir, name, child.gap)
	}
	when CANDIDATE {
		fd := store.lock_submission(child.dir, name)
	} else {
		fd := store.lock_private(child.dir, name)
	}
	if boundary != nil {boundary(nil, nil, 0, nil, 0)}
	code := 0
	info: posix.stat_t
	if (boundary != nil && (!child.gap_seen || !child.gap_ok)) ||
	   (fd >= 0 && posix.fstat(fd, &info) != .OK) {
		code = 21
	} else if !empty(child^) ||
	          !send(child, .Outcome, i32(fd), 0, u64(u32(info.st_dev)), u64(info.st_ino)) ||
	          !receive(child, .Finish) || !command_eof(child) {
		code = 22
	}
	if fd >= 0 {
		when store.RACE_AUDIT {
			closed := store.race_close(fd)
		} else {
			closed := posix.close(fd)
		}
		if closed != .OK && code == 0 {code = 23}
	}
	return code
}

checkpoint :: proc "c" (user: rawptr, stage, fd, error: c.int) {
	context = runtime.default_context()
	child := cast(^Child)user
	if child == nil || child.gap_seen || stage != child.gap {return}
	child.gap_seen = true
	child.gap_ok = empty(child^) && send(child, .Gap, fd, error) && receive(child, .Resume)
}
