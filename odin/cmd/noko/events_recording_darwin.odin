#+build darwin
package main

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import evs "../../eventsserve"

Ees_Recording :: struct {
	active: bool,
	info: posix.stat_t,
	hash: sha2.Context_256,
	read: i64,
	line: [dynamic]u8,
}

ees_recording_close :: proc(recording: ^Ees_Recording) {
	delete(recording.line)
	recording^ = {}
}

@(private = "file")
ees_recording_fd :: proc(host: ^Ees_Sources, r: ^Ees_Reader) -> (fd: i32, info: posix.stat_t, ok: bool) {
	opened, found := ees_source_open_path(host.config.root_fd, r.relative, false)
	fd = opened
	if found != .Ok do return -1, {}, false
	if posix.fstat(posix.FD(fd), &info) != .OK || !ees_same_file(info, r.input_info) {
		_ = posix.close(posix.FD(fd))
		return -1, {}, false
	}
	return fd, info, true
}

@(private = "file")
ees_recording_hash :: proc(recording: ^Ees_Recording) -> (out: [64]u8) {
	copy := recording.hash
	digest: evs.Digest
	sha2.final(&copy, digest[:])
	return evs.digest_text(digest)
}

@(private = "file")
ees_recording_read :: proc(fd: i32, buf: []u8, offset: i64) -> int {
	for {
		n := posix.pread(posix.FD(fd), raw_data(buf), c.size_t(len(buf)), posix.off_t(offset))
		if n < 0 && posix.errno() == .EINTR do continue
		return int(n)
	}
}

@(private = "file")
ees_recording_stable :: proc(host: ^Ees_Sources, r: ^Ees_Reader, fd: i32, expected: posix.stat_t) -> bool {
	opened: posix.stat_t
	if posix.fstat(posix.FD(fd), &opened) != .OK || !rd_same_snapshot(opened, expected) do return false
	named, info, ok := ees_recording_fd(host, r)
	if !ok do return false
	return posix.close(posix.FD(named)) == .OK && rd_same_snapshot(info, expected)
}

ees_recording_current :: proc(host: ^Ees_Sources, r: ^Ees_Reader) -> bool {
	fd, info, ok := ees_recording_fd(host, r)
	if !ok do return false
	return posix.close(posix.FD(fd)) == .OK && r.recording.active && rd_same_snapshot(info, r.recording.info)
}

@(private = "file")
ees_recording_prefix :: proc(r: ^Ees_Reader, fd: i32, info: posix.stat_t, p: Ees_Position) -> Ees_Observation {
	if i64(info.st_size) < p.offset do return .Invalid
	recording := &r.recording
	if !recording.active || !rd_same_snapshot(info, recording.info) || recording.read > p.offset {
		recording.active, recording.info, recording.read = true, info, 0
		clear(&recording.line)
		sha2.init_256(&recording.hash)
	}
	if recording.read < p.offset {
		buf: [EES_SOURCE_CHUNK]u8
		want := int(min(i64(len(buf)), p.offset - recording.read))
		n := ees_recording_read(fd, buf[:want], recording.read)
		if n <= 0 do return .Invalid
		recording.read += i64(n)
		sha2.update(&recording.hash, buf[:n])
		if recording.read < p.offset do return .More
	}
	if p.offset != 0 {
		hash := ees_recording_hash(recording)
		if string(hash[:]) != p.prefix do return .Invalid
	}
	return .Ready
}

ees_recording_verify :: proc(host: ^Ees_Sources, r: ^Ees_Reader, p: Ees_Position) -> Ees_Observation {
	fd, info, ok := ees_recording_fd(host, r)
	if !ok do return .Invalid
	result := ees_recording_prefix(r, fd, info, p)
	stable := ees_recording_stable(host, r, fd, info)
	closed := posix.close(posix.FD(fd)) == .OK
	if !closed do return .Invalid
	if !stable {
		r.recording.active = false
		return .More
	}
	return result
}

@(private = "file")
ees_recording_line :: proc(host: ^Ees_Sources, r: ^Ees_Reader, fd: i32, info: posix.stat_t, cp: ^Ees_Checkpoint, a: mem.Allocator) -> Ees_Observation {
	prefix := ees_recording_prefix(r, fd, info, cp.position)
	if prefix != .Ready do return prefix
	recording := &r.recording
	buf: [EES_SOURCE_CHUNK]u8
	if i64(len(recording.line)) > max(i64) - recording.read do return .Invalid
	n := ees_recording_read(fd, buf[:], recording.read + i64(len(recording.line)))
	if n < 0 do return .Invalid
	if n == 0 do return .Idle
	count, frame := evs.source_frame(buf[:n], len(recording.line))
	if frame == .Oversize do return .Invalid
	if recording.line == nil do recording.line = make([dynamic]u8, host.allocator)
	added, err := append(&recording.line, ..buf[:count])
	if err != nil || added != count do return .Invalid
	if frame != .Complete do return .More
	line := recording.line[:len(recording.line)-1]
	page, valid := evs.recording_page(line, r.binding, cp.position.token, ees_source_second(), a)
	if !valid || i64(len(recording.line)) > max(i64) - recording.read do return .Invalid
	sha2.update(&recording.hash, recording.line[:])
	recording.read += i64(len(recording.line))
	proof := ees_recording_hash(recording)
	prefix_text, alloc_err := make([]u8, len(proof), a)
	if alloc_err != nil do return .Invalid
	copy(prefix_text, proof[:])
	cp.candidate = {offset = recording.read, token = page.next, prefix = string(prefix_text)}
	cp.events = page.events
	clear(&recording.line)
	return .Ready
}

ees_recording_pass :: proc(host: ^Ees_Sources, r: ^Ees_Reader, cp: ^Ees_Checkpoint, a: mem.Allocator) -> Ees_Observation {
	fd, info, ok := ees_recording_fd(host, r)
	if !ok do return .Invalid
	result := ees_recording_line(host, r, fd, info, cp, a)
	stable := ees_recording_stable(host, r, fd, info)
	closed := posix.close(posix.FD(fd)) == .OK
	if !closed do return .Invalid
	if !stable {
		r.recording.active = false
		return .More
	}
	return result
}
