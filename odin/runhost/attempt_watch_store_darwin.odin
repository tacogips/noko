package runhost

import "core:mem"
import "core:sys/posix"

import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"

WATCH_MANIFEST_NAME :: "watch-manifest"
WATCH_PROMPT_NAME :: "watch-prompt"

@(private)
Watch_Input :: struct {
	header: rs.Header,
	manifest: st.Watch_Manifest,
	policy: rc.Policy,
	text: [rp.WATCH_MAX_PROMPT_BYTES]u8,
}

@(private)
watch_input_clear :: proc(input: ^Watch_Input) {
	if input != nil {mem.zero_explicit(input, size_of(Watch_Input))}
}

// The containing host directory is private and exclusively owned. Publish
// the prompt and the manifest before the binding and journal can select them.
@(private)
watch_stage_input :: proc(dir: i32, device: u64, binding, manifest: []u8, prompt: string) -> st.Reason {
	if _, _, _, ok := open_watch_binding(binding, manifest, prompt); !ok {return .Invalid}
	if r := write_immutable(dir, WATCH_PROMPT_NAME, transmute([]u8)prompt, device); r != .None {
		return r
	}
	return write_immutable(dir, WATCH_MANIFEST_NAME, manifest, device)
}

// The caller owns and wipes the output. Clear it even on a short read or
// rejected manifest. No caller may retain a string into it after clearing.
@(private)
watch_read_input :: proc(dir: i32, device: u64, binding: []u8, out: ^Watch_Input) -> (reason: st.Reason) {
	if out == nil {return .Invalid}
	watch_input_clear(out)
	defer if reason != .None {watch_input_clear(out)}
	if watch_binding_mode(binding) == .Off {return .Invalid}
	bytes: [st.WATCH_MANIFEST_BYTES]u8
	fd, n, r := open_private_file(dir, WATCH_MANIFEST_NAME, bytes[:], len(bytes), device)
	if r != .None {return r}
	if posix.close(posix.FD(fd)) != .OK {return .IO}

	expected: st.Digest
	copy(expected[:], binding[168:200])
	pin, decoded := st.watch_manifest_decode(bytes[:n], expected)
	if !decoded {return .Corrupt}
	fd, n, r = open_private_file(dir, WATCH_PROMPT_NAME, out.text[:], int(pin.prompt.size), device)
	if r != .None {return r}
	if posix.close(posix.FD(fd)) != .OK {return .IO}
	h, m, p, valid := open_watch_binding(binding, bytes[:], string(out.text[:n]))
	if !valid {return .Corrupt}
	out.header, out.manifest, out.policy = h, m, p
	return .None
}

@(private)
watch_blob_name :: proc(buf: ^[66]u8, hash: st.Digest) -> string {
	digest := hash
	copy(buf[:2], "w-")
	hex_lower(buf[2:], digest[:])
	return string(buf[:])
}

// Same-name recovery is legal only for identical frozen bytes. Sync the
// reused file as well, since a crash could have preceded the first fsync.
@(private)
watch_stage_blob :: proc(dir: i32, device: u64, data, scratch: []u8) -> (rs.Ref, st.Reason) {
	if len(data) == 0 || len(data) > st.MONITOR_IMAGE_MAX || len(scratch) < len(data) {
		return {}, .Invalid
	}
	source, target := uintptr(raw_data(data)), uintptr(raw_data(scratch))
	distance := source - target if source >= target else target - source
	if distance < uintptr(len(data)) {return {}, .Invalid}
	ref := ref_of(data)
	nbuf: [66]u8
	name := watch_blob_name(&nbuf, ref.hash)
	reason := write_immutable(dir, name, data, device)
	if reason == .None {return ref, .None}
	if reason != .Stale {return {}, reason}

	fd, n, r := open_private_file(dir, name, scratch, len(data), device)
	if r != .None {return {}, r}
	result := st.Reason.Corrupt
	if string(scratch[:n]) == string(data) {
		result = sync_file_and_dir(fd, dir)
		if result == .None && !private_file_unchanged(dir, name, fd, device, scratch[:n], ref.hash) {
			result = .Policy
		}
	}
	if posix.close(posix.FD(fd)) != .OK && result == .None {result = .IO}
	if result != .None {return {}, result}
	return ref, .None
}

// The caller supplies this reference from a selected frame or a selected row.
// The buffer is scratch and may not be retained by a worker.
@(private)
watch_read_blob :: proc(dir: i32, device: u64, ref: rs.Ref, scratch: []u8) -> (int, st.Reason) {
	if ref.size == 0 || ref.hash == {} || ref.size > st.MONITOR_IMAGE_MAX || int(ref.size) > len(scratch) {
		return 0, .Invalid
	}
	nbuf: [66]u8
	name := watch_blob_name(&nbuf, ref.hash)
	fd, n, r := open_private_file(dir, name, scratch, int(ref.size), device)
	if r != .None {return 0, r}
	if posix.close(posix.FD(fd)) != .OK {return 0, .IO}
	if sha256(scratch[:n]) != ref.hash {return 0, .Corrupt}
	return n, .None
}

@(private)
Watch_Delta_Reader :: struct {
	dir: i32,
	device: u64,
	previous: st.Digest, // starts at the selected manifest commitment
	last: st.Watch_Delta,
}

@(private)
watch_read_selected_delta :: proc(ctx: rawptr, predecessor, successor, attachment: st.Digest, record: rs.Record) -> bool {
	reader := (^Watch_Delta_Reader)(ctx)
	if reader == nil || successor == {} {return false}
	buf: [st.WATCH_DELTA_BYTES]u8
	ref := rs.Ref{size = st.WATCH_DELTA_BYTES, hash = attachment}
	n, reason := watch_read_blob(reader.dir, reader.device, ref, buf[:])
	if reason != .None {return false}
	row, valid := st.decode_watch_delta(buf[:n], attachment, reader.previous, predecessor, record)
	if !valid {return false}
	reader.previous, reader.last = attachment, row
	return true
}
