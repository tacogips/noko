package connector_transport

import "core:sys/posix"

// Stage beside an authorized parent, then pass the one-shot publication gate
// after the file has been synced and closed. The gate owns the durable claim.
save_bytes_at :: proc(parent: posix.FD, leaf: string, bytes: []u8, replace: bool,
                     live, before_publish: Save_Admission, probe: Save_Probe = {}) -> Save_Result {
	if live.allowed == nil || before_publish.allowed == nil || !live.allowed(live.ctx, i32(parent)) {
		return .Failed
	}
	duplicate := posix.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if duplicate < 0 {return .Failed}
	part: Part
	if !part_create_owned(&part, i32(duplicate), leaf, replace, probe, live) {return .Failed}
	defer part_abort(&part)
	offset := 0
	for offset < len(bytes) {
		if !live.allowed(live.ctx, part.dir) || !probe_passes(probe, .Write) {return .Failed}
		end := offset + min(len(bytes)-offset, 64*1024)
		if !write_all(part.fd, bytes[offset:end]) {return .Failed}
		offset = end
	}
	result := part_commit(&part, probe, before_publish)
	cleaned := part_abort(&part)
	if result == .Ok && !cleaned {return .Unsynced}
	return result
}
