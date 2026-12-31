package main

import "core:c"
import "core:sys/posix"
import "core:time"

confine :: proc(device, inode: u64) -> bool {
	target := posix.getenv("X_LOCKPROBE_TARGET")
	info: posix.stat_t
	if target == nil || posix.lstat(target, &info) != .OK ||
	   u64(u32(info.st_dev)) != device || u64(info.st_ino) != inode {return false}
	// The mapped evidence is already live. No child opens it by path.
	profile: cstring = "(version 1)(deny default)(deny network*)(allow file-read* file-write* (subpath (param \"TARGET\")))"
	params := [?]cstring{"TARGET", target, nil}
	return sandbox_init_with_parameters(profile, 0, &params[0], nil) == 0
}

empty :: proc(child: Child) -> bool {
	wait := posix.pollfd{fd = child.input, events = {.IN}}
	for time.tick_diff(time.tick_now(), child.deadline) > 0 {
		got := posix.poll(&wait, 1, 0)
		if got < 0 && posix.errno() == .EINTR {continue}
		return got == 0
	}
	return false
}

ready :: proc(fd: posix.FD, events: posix.Poll_Event, deadline: time.Tick) -> bool {
	for {
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 {return false}
		wait := posix.pollfd{fd = fd, events = events}
		got := posix.poll(&wait, 1, c.int(1 + (left - 1) / time.Millisecond))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got != 1 || wait.revents & {.ERR, .NVAL} != {} {return false}
		return (events <= wait.revents || (.IN in events && .HUP in wait.revents)) &&
			time.tick_diff(time.tick_now(), deadline) > 0
	}
}

transfer :: proc(child: ^Child, frame: ^Frame, $writing: bool) -> bool {
	bytes := (cast(^[size_of(Frame)]u8)frame)[:]
	when writing {
		fd := child.output
		events: posix.Poll_Event = {.OUT}
	} else {
		fd := child.input
		events: posix.Poll_Event = {.IN}
	}
	deadline := time.tick_add(time.tick_now(), min(6 * time.Second,
		time.tick_diff(time.tick_now(), child.deadline)))
	for len(bytes) > 0 {
		if !ready(fd, events, deadline) {return false}
		when writing {
			count := posix.write(fd, raw_data(bytes), uint(len(bytes)))
		} else {
			count := posix.read(fd, raw_data(bytes), uint(len(bytes)))
		}
		if count < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		if count <= 0 || count > len(bytes) {return false}
		bytes = bytes[int(count):]
	}
	return true
}

expected :: proc(child: ^Child, stage: Stage) -> Frame {
	frame := child.base
	frame.challenge, frame.stage = child.keys[stage], stage
	return frame
}

send :: proc(child: ^Child, stage: Stage, result: i32 = 0, error: i32 = 0, device: u64 = 0, inode: u64 = 0) -> bool {
	frame := expected(child, stage)
	frame.result, frame.error, frame.device, frame.inode = result, error, device, inode
	return transfer(child, &frame, true)
}

receive :: proc(child: ^Child, stage: Stage) -> bool {
	frame: Frame
	return transfer(child, &frame, false) && frame == expected(child, stage)
}

command_eof :: proc(child: ^Child) -> bool {
	deadline := time.tick_add(time.tick_now(), min(6 * time.Second,
		time.tick_diff(time.tick_now(), child.deadline)))
	for ready(child.input, {.IN}, deadline) {
		byte: u8
		count := posix.read(child.input, &byte, 1)
		if count < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		return count == 0
	}
	return false
}
