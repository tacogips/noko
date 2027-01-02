package x

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import soc "../soceffects"
import transport "../transport"
import "spec"

MEDIA_LEGACY_CHUNK :: u64(1024 * 1024)
MEDIA_V2_CHUNK :: u64(4 * 1024 * 1024)
MEDIA_MAX_ATTACHMENT_BYTES :: u64(512_000_000)
MEDIA_MAX_PHASES :: 492
MEDIA_MAX_POLLS :: u8(10)

media_chunk :: proc(legacy_post: bool) -> u64 {
	return MEDIA_LEGACY_CHUNK if legacy_post else MEDIA_V2_CHUNK
}

// The index is outside the partition if its start is at or beyond EOF.
media_region :: proc(total, index: u64, legacy_post: bool) -> (soc.Region, bool) {
	chunk := media_chunk(legacy_post)
	if total == 0 || total > MEDIA_MAX_ATTACHMENT_BYTES || index > (total - 1) / chunk {return {}, false}
	return soc.upload_region(total, index * chunk, chunk)
}

// Acknowledgment advances only to the exact exclusive end of this APPEND.
media_acknowledge :: proc(total, prior_files: u64, region: soc.Region, reported: u64,
                          matched, legacy_post: bool) -> (u64, bool) {
	if !matched || total > MEDIA_MAX_ATTACHMENT_BYTES ||
	   prior_files > MEDIA_MAX_ATTACHMENT_BYTES - total {return 0, false}
	exact, ok := media_region(total, region.offset / media_chunk(legacy_post), legacy_post)
	if !ok || exact != region || reported != region.offset + region.length {return 0, false}
	return prior_files + reported, true
}

@(private)
media_live :: proc(ctx: ^soc.Context) -> bool {
	return ctx != nil && ctx.deadline != {} && time.tick_diff(time.tick_now(), ctx.deadline) > 0 &&
	       !transport.cancelled(ctx.cancel) && ctx.live != nil && ctx.live(ctx.user)
}

@(private)
media_resolve_file :: proc(roots: []File_Root, absolute: string) -> (posix.FD, string, bool) {
	if !spec.absolute_input_path(absolute) {return -1, "", false}
	best := 0
	fd: posix.FD = -1
	for root, i in roots {
		if root.root < 0 || (root.path != "/" && !spec.absolute_input_path(root.path)) {return -1, "", false}
		for prior in roots[:i] {
			if prior.path == root.path {return -1, "", false}
		}
		n := len(root.path)
		if n <= best || n >= len(absolute) || !strings.has_prefix(absolute, root.path) {continue}
		if root.path != "/" && absolute[n] != '/' {continue}
		best, fd = n, root.root
	}
	if best == 0 {return -1, "", false}
	if best != 1 {best += 1}
	return fd, absolute[best:], true
}

@(private)
Media_File_Gate :: struct {
	ctx: ^soc.Context,
	relative, absolute: string,
}

@(private)
media_file_gate_live :: proc(user: rawptr) -> bool {
	return media_live((cast(^Media_File_Gate)user).ctx)
}

@(private)
media_file_gate_allow :: proc(user: rawptr, request: soc.Authorization) -> bool {
	gate := cast(^Media_File_Gate)user
	if request.point != .Read || request.file_path != gate.relative || gate.ctx.authorize == nil {return false}
	request := request
	request.file_path = gate.absolute
	return gate.ctx.authorize(gate.ctx.user, request)
}

// Used when a literal path has no frozen size/digest yet. The host supplies
// policy anchors and a real path-specific authorizer. Ref.path is absolute.
media_describe_file :: proc(ctx: ^soc.Context, access: soc.Access, rights: File_Rights,
                            path: string, limit: u64, a: mem.Allocator) -> (spec.File_Ref, soc.Category) {
	granted := false
	for entry in rights.read {
		if entry != path {continue}
		if granted {return {}, .Denied}
		granted = true
	}
	root, relative, found := media_resolve_file(rights.roots, path)
	_, safe := media_basename(path)
	if !granted || !found || !safe || ctx == nil || limit == 0 || limit > spec.MAX_FILE_BYTES {return {}, .Denied}
	gate := Media_File_Gate{ctx, relative, path}
	check := ctx^
	check.user, check.live, check.authorize = &gate, media_file_gate_live, media_file_gate_allow
	observed, result := soc.file_preview(&check, access, root, relative, limit, a)
	if result != .Complete {return {}, result}
	return {path = path, length = observed.length, sha256 = observed.digest}, .Complete
}

// Preview and apply pin through the same routine, since the exact standalone
// wire digest incorporates the snapshot. No file content is kept in memory.
@(private)
media_pin_file :: proc(ctx: ^soc.Context, access: soc.Access, roots: []File_Root, expected: spec.File_Ref,
                       limit: u64, pin: ^soc.Checked_File, a: mem.Allocator) -> (soc.File_Ref, soc.Category) {
	root, relative, found := media_resolve_file(roots, expected.path)
	if !found || ctx == nil {return {}, .Denied}
	gate := Media_File_Gate{ctx, relative, expected.path}
	check := ctx^
	check.user, check.live, check.authorize = &gate, media_file_gate_live, media_file_gate_allow
	observed, result := soc.file_preview(&check, access, root, relative, limit, a)
	if result != .Complete {return {}, result}
	if observed.length != expected.length || observed.digest != expected.sha256 {return {}, .Unsent}
	result = soc.file_pin(&check, access, root, observed, limit, pin, a)
	return observed, result
}

// Scan only the immutable anonymous snapshot. Carry exactly boundary-1 bytes
// between blocks so even a delimiter split over reads is detected.
@(private)
media_boundary_clear :: proc(ctx: ^soc.Context, pin: ^soc.Checked_File, boundary: string,
                             a: mem.Allocator) -> bool {
	if !pin.open || len(boundary) == 0 || len(boundary) > 70 || pin.length > spec.MAX_FILE_BYTES {return false}
	block :: 64 * 1024
	buf, err := make([]u8, block + len(boundary) - 1, a)
	if err != nil {return false}
	defer delete(buf, a)
	offset: u64
	carried := 0
	for offset < pin.length {
		if !media_live(ctx) {return false}
		want := min(u64(block), pin.length - offset)
		n := posix.pread(pin.fd, raw_data(buf[carried:]), uint(want), posix.off_t(offset))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || u64(n) > want {return false}
		used := carried + n
		if strings.contains(string(buf[:used]), boundary) {return false}
		carried = min(used, len(boundary) - 1)
		copy(buf[:carried], buf[used-carried:used])
		offset += u64(n)
	}
	return true
}
