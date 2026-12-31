#+build darwin
package deliverylocal

import "core:mem"
import "core:sys/posix"
import dd ".."

// lifetime: each checked entry borrows the caller's single synchronous IO
// latch. The caller owns all retained nodes, even when observation stops.
@(private)
release_decode_evidence_checked :: proc(bytes: []u8, workspace: dd.Root_ID, pin: dd.Bundle_Pin,
                                         io: ^Read_IO_Check) -> (Stage_Creation, Read_IO_Failure) {
	creation, _ := release_decode_evidence_impl(bytes, workspace, pin, io, true)
	return creation, read_io_failure(io)
}

@(private)
release_decode_evidence_impl :: proc(bytes: []u8, workspace: dd.Root_ID, pin: dd.Bundle_Pin,
                                      io: ^Read_IO_Check, $checked: bool) -> (Stage_Creation, dd.Error) {
	if !read_io_ready(io, checked) do return {}, read_io_primary(io, checked)
	if len(bytes) != STAGE_METADATA_SIZE do return {}, read_io_primary(io, checked, .Identity)
	// Hashing, comparing and decoding this fixed-size record fit one unit.
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	end :: STAGE_METADATA_SIZE - len(dd.Digest{})
	sum := record_digest(bytes[:end])
	if string(bytes[:len(STAGE_METADATA_MAGIC)]) != STAGE_METADATA_MAGIC ||
	   string(bytes[end:]) != string(sum[:]) {return {}, read_io_primary(io, checked, .Identity)}
	wire := Record_Wire{data = bytes[len(STAGE_METADATA_MAGIC):end], reading = true, ok = true}
	id: dd.Root_ID
	pinned: dd.Bundle_Pin
	creation: Stage_Creation
	wire_stage_metadata(&wire, &id, &pinned, &creation)
	if !wire.ok || wire.offset != len(wire.data) || id != workspace || pinned != pin {
		return {}, read_io_primary(io, checked, .Identity)
	}
	if !read_io_tick(io, checked, 0) do return {}, read_io_primary(io, checked)
	return creation, .None
}

@(private = "file")
release_observe_ready :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		if r != nil do read_io_cleanup(io, checked, r.cleanup)
		if !read_io_ready(io, checked) do return false
		if r == nil {
			read_io_primary(io, checked, .Invalid)
			return false
		}
	}
	return true
}

@(private = "file")
release_observe_open :: proc(node: ^Release_Source_Node, parent: posix.FD, name: cstring, mode: u16,
                              device: u64, cleanup: ^dd.Error, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked do return release_open_node_checked(node, parent, name, mode, device, io).primary
	else do return release_open_node(node, parent, name, mode, device, cleanup)
}

@(private = "file")
release_observe_current :: proc(node: ^Release_Source_Node, io: ^Read_IO_Check, $checked: bool) -> bool {
	when checked {
		ok, failure := release_node_current_checked(node, io)
		return ok && failure == {}
	} else {
		return release_node_current(node)
	}
}

// On failure, out retains its original files and description. Only the new
// plist/icon allocations are freed here. The held nodes remain in r for the
// caller's unconditional reverse-order teardown.
@(private)
release_observe_app_checked :: proc(r: ^Release_Source_Read, creation: ^Stage_Creation,
                                     bundle: ^dd.Bundle, e: ^Release_Source_Expected, out: ^Release_Source,
                                     io: ^Read_IO_Check) -> Read_IO_Failure {
	pending: [dd.BUNDLE_MEMBER_COUNT][]u8
	release_observe_app_impl(r, creation, bundle, e, out, &pending, io, true)
	if !read_io_ready(io, true) {
		#reverse for bytes in pending {
			if bytes != nil do read_io_cleanup(io, true, read_io_free_error(delete(bytes, out.allocator)))
		}
	}
	return read_io_failure(io)
}

@(private)
release_observe_app_impl :: proc(r: ^Release_Source_Read, creation: ^Stage_Creation,
                                  bundle: ^dd.Bundle, e: ^Release_Source_Expected, out: ^Release_Source,
                                  pending: ^[dd.BUNDLE_MEMBER_COUNT][]u8, io: ^Read_IO_Check,
                                  $checked: bool) -> dd.Error {
	if !release_observe_ready(r, io, checked) do return read_io_primary(io, checked)
	when checked {
		if creation == nil || bundle == nil || e == nil || out == nil || !r.stage_box.held {
			return read_io_primary(io, checked, .Invalid)
		}
	}
	device := e.workspace.id.device
	err := release_observe_open(&r.app[0], r.stage_box.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, device, &r.cleanup, io, checked)
	if err != .None || !read_io_ready(io, checked) do return err
	if metadata_pin(r.app[0].node) != creation.nodes[0] do return read_io_primary(io, checked, .Identity)
	observed := BUNDLE_LAYOUT
	for part, i in install_layout {
		node := &r.app[i+1]
		err = release_observe_open(node, r.app[part.parent+1].fd, part.name, part.mode, device, &r.cleanup, io, checked)
		if err != .None || !read_io_ready(io, checked) do return err
		if metadata_pin(node.node) != creation.nodes[i+1] do return read_io_primary(io, checked, .Identity)
		observed[i].mode = mode_of(node.node.stat) & 0o777
		if part.kind == .Directory do continue
		bytes: []u8
		if part.kind == .Executable {
			bytes = out.files[i]
			// Compare the staged executable directly to the actual build file.
			when checked {
				if u64(len(bytes)) > member_limit(i) {
					if node.node.stat.st_size != posix.off_t(len(bytes)) do return read_io_primary(io, checked, .Pin)
					return read_io_primary(io, checked, .Bounds)
				}
				failure := release_readback_checked(node, bytes, io)
				if failure != {} do return failure.primary
			} else {
				if err = release_readback(node, bytes); err != .None do return err
			}
		} else {
			when checked {
				if out.files[i] != nil do return read_io_primary(io, checked, .Invalid)
				failure: Read_IO_Failure
				bytes, failure = release_read_checked(node, int(member_limit(i)), out.allocator, io)
				if failure != {} do return failure.primary
				pending[i] = bytes
			} else {
				bytes, err = release_read(node, int(member_limit(i)), out.allocator)
				if err != .None do return err
				out.files[i] = bytes
			}
		}
		observed[i].length = u64(len(bytes))
		observed[i].digest = hash_bytes_impl(bytes, io, checked)
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if part.kind == .Icon && observed[i].digest != e.icon do return read_io_primary(io, checked, .Icon)
		if err = release_member_content_impl(part.kind, bytes, bundle, io, checked); err != .None do return err
	}
	if observed != bundle.members do return read_io_primary(io, checked, .Pin)
	// This tree serialization uses only the fixed observed layout and a
	// 4096-byte buffer. Keep it and its independent hash as one unit.
	if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	observed_bundle := dd.Bundle{members = observed}
	tree := tree_digest(&observed_bundle)
	when !checked {
		out.description.members = observed
		out.description.tree_digest = tree
	}
	if tree != bundle.tree_digest || tree != e.tree do return read_io_primary(io, checked, .Pin)
	if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	when checked {
		for &bytes, i in pending^ {
			if bytes != nil {
				out.files[i] = bytes
				bytes = nil
			}
		}
		out.description.members = observed
		out.description.tree_digest = tree
	}
	return .None
}

@(private)
release_member_content_checked :: proc(kind: dd.Member_Kind, bytes: []u8, bundle: ^dd.Bundle,
                                        io: ^Read_IO_Check) -> Read_IO_Failure {
	release_member_content_impl(kind, bytes, bundle, io, true)
	return read_io_failure(io)
}

@(private)
release_member_content_impl :: proc(kind: dd.Member_Kind, bytes: []u8, bundle: ^dd.Bundle,
                                     io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	#partial switch kind {
	case .Plist:
		when checked {
			if bundle == nil do return read_io_primary(io, checked, .Invalid)
		}
		// The version parser and rendered buffer bound all work, including
		// equality (strings with different lengths fail before comparison).
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		plist: [4096]u8
		if string(bytes) != render_plist(bundle.version, bundle.build_number, plist[:]) {
			return read_io_primary(io, checked, .Metadata)
		}
		if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	case .Icon:
		when checked {
			if !valid_icon_impl(bytes, io.progress, true) do return read_io_primary(io, checked, .Icon)
		} else {
			if !valid_icon(bytes) do return .Icon
		}
	}
	return .None
}

@(private)
release_nodes_current_checked :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_nodes_current_impl(r, io, true)
	return read_io_failure(io)
}

@(private)
release_nodes_current_impl :: proc(r: ^Release_Source_Read, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !release_observe_ready(r, io, checked) do return read_io_primary(io, checked)
	for &held in r.app {
		if !release_observe_current(&held, io, checked) {
			when checked do return read_io_primary(io, checked)
			return .Identity
		}
	}
	boxes := [?]^Release_Source_Node{&r.build_box, &r.stage_box, &r.build_record, &r.bundle_record, &r.evidence}
	for held in boxes {
		if !release_observe_current(held, io, checked) {
			when checked do return read_io_primary(io, checked)
			return .Identity
		}
	}
	for &image in r.images {
		if !release_observe_current(&image, io, checked) {
			when checked do return read_io_primary(io, checked)
			return .Identity
		}
	}
	return .None
}

// The caller owns the exact-size build record only on success.
@(private)
release_hold_build_record_checked :: proc(r: ^Release_Source_Read, parent: posix.FD, name: cstring, device: u64,
                                            allocator: mem.Allocator, io: ^Read_IO_Check) -> ([]u8, Read_IO_Failure) {
	bytes, _ := release_hold_build_record_impl(r, parent, name, device, allocator, io, true)
	return bytes, read_io_failure(io)
}

@(private)
release_hold_build_record_impl :: proc(r: ^Release_Source_Read, parent: posix.FD, name: cstring, device: u64,
                                        allocator: mem.Allocator, io: ^Read_IO_Check, $checked: bool) -> ([]u8, dd.Error) {
	if !release_observe_ready(r, io, checked) do return nil, read_io_primary(io, checked)
	err := release_observe_open(&r.build_box, parent, name, DIR_MODE | 0o700, device, &r.cleanup, io, checked)
	if err != .None || !read_io_ready(io, checked) do return nil, err
	build_names := RELEASE_BUILD_NAMES
	when checked {
		err = release_exact_names_checked(r.build_box.fd, build_names[:], io).primary
	} else {
		err = release_exact_names(r.build_box.fd, build_names[:], &r.cleanup)
	}
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return nil, err
	err = release_observe_open(&r.build_record, r.build_box.fd, BUILD_RECORD, FILE_MODE | 0o600, device, &r.cleanup, io, checked)
	if err != .None || !read_io_ready(io, checked) do return nil, err
	when checked {
		bytes, failure := release_read_checked(&r.build_record, dd.MAX_RECORD_BYTES, allocator, io)
		return bytes, failure.primary
	} else {
		return release_read(&r.build_record, dd.MAX_RECORD_BYTES, allocator)
	}
}

// Publish exact raw bytes together with decoded pins, after both are admitted.
@(private)
release_hold_evidence_checked :: proc(r: ^Release_Source_Read, store: ^Directory, name: cstring, workspace: dd.Root_ID,
                                       pin: dd.Bundle_Pin, evidence: ^[STAGE_METADATA_SIZE]u8,
                                       io: ^Read_IO_Check) -> (Stage_Creation, Read_IO_Failure) {
	creation, _ := release_hold_evidence_impl(r, store, name, workspace, pin, evidence, io, true)
	return creation, read_io_failure(io)
}

@(private)
release_hold_evidence_impl :: proc(r: ^Release_Source_Read, store: ^Directory, name: cstring, workspace: dd.Root_ID,
                                     pin: dd.Bundle_Pin, evidence: ^[STAGE_METADATA_SIZE]u8,
                                     io: ^Read_IO_Check, $checked: bool) -> (Stage_Creation, dd.Error) {
	if !release_observe_ready(r, io, checked) do return {}, read_io_primary(io, checked)
	when checked {
		if store == nil || evidence == nil do return {}, read_io_primary(io, checked, .Invalid)
	}
	err := release_observe_open(&r.evidence, store.fd, name, FILE_MODE | 0o400, workspace.device, &r.cleanup, io, checked)
	if err != .None || !read_io_ready(io, checked) do return {}, err
	if r.evidence.node.stat.st_size != len(evidence) do return {}, read_io_primary(io, checked, .Identity)
	target := evidence
	when checked {
		scratch: [STAGE_METADATA_SIZE]u8
		target = &scratch
		if failure := read_exact_checked(r.evidence.fd, target[:], 0, io); failure != {} do return {}, failure.primary
	} else {
		if err = read_exact(r.evidence.fd, target[:], 0); err != .None do return {}, err
	}
	if !release_observe_current(&r.evidence, io, checked) {
		when checked do return {}, read_io_primary(io, checked)
		return {}, .Identity
	}
	creation, decoded := release_decode_evidence_impl(target[:], workspace, pin, io, checked)
	when checked {
		if decoded == .None && read_io_ready(io, checked) do evidence^ = target^
	}
	return creation, decoded
}
