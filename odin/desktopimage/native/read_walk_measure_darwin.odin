#+build darwin
package imagenative

import "core:slice"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private)
Source_Walk_Files :: [Source_Copy_Slot]Held_File_Observation

@(private)
source_walk_recheck_impl :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	if now := source_walk_current(o, checked, c); engine_bad(now) do return now
	when checked {
		if edges := source_walk_edges_checked(c, o, nodes); engine_bad(edges) do return edges
		if outer := source_copy_list_checked(c, o, .Candidate, true); engine_bad(outer) do return outer
	} else {
		if err := source_walk_edges(o, nodes); err != .None do return source_copy_error(err)
		if outer := source_copy_list(o, .Candidate, true); engine_bad(outer) do return outer
	}
	for slot in Source_Copy_Slot {
		scope := source_copy_scope(o, slot)
		ticket := source_copy_ticket(o, slot, scope)
		pin := &o._nodes[slot].creation
		got: Held_Metadata_Observation
		fail: Held_Metadata_Failure
		when checked {
			got, fail = held_metadata_reobserve_checked(c, nodes[slot].fd, scope, ticket, nil)
		} else {
			got, fail = held_metadata_reobserve(nodes[slot].fd, scope, ticket, nil)
		}
		if fail != {} do return source_copy_error(fail.primary, fail.cleanup)
		if err := held_metadata_compare(&got, scope, pin.identity.id, .Creation_Pin, pin, ticket, {}); err != .None {
			return source_copy_error(err)
		}
		when checked {
			if out := read_tick(c, 0); engine_bad(out) do return out
		}
		if scope.kind == .Directory {
			when checked {
				if out := source_walk_list_checked(c, o, nodes, slot); engine_bad(out) do return out
			} else {
				if out := source_walk_list(o, nodes, slot); engine_bad(out) do return out
			}
		}
	}
	when checked {
		return source_walk_edges_checked(c, o, nodes)
	} else {
		return source_copy_error(source_walk_edges(o, nodes))
	}
}

@(private)
source_walk_open_nodes_impl :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	for slot in Source_Copy_Slot {
		if now := source_walk_current(o, checked, c); engine_bad(now) do return now
		captured := &o._nodes[slot]
		spec := held_tree_spec(source_copy_tree_slot(slot))
		mode: u16 = 0o700 if slot < .App else spec.mode
		id := captured.creation.identity.id
		if !captured.owned || id.device != o._boundary.grant.parent.device || id == o._boundary.grant.parent {
			return engine_refuse(.Identity)
		}
		for i in 0 ..< int(slot) {
			if held_tree_identity(nodes[Source_Copy_Slot(i)].stat).id == id do return engine_refuse(.Identity)
		}
		err := held_tree_open_node_impl(
			&nodes[slot], source_walk_parent(o, nodes, slot), source_copy_leaf(o, slot),
			source_copy_kind(slot) == .Directory, mode, id, posix.geteuid(), held_tree_limit(spec.kind), checked, c,
		)
		if err != .None do return source_copy_error(err)
		if !held_tree_stable(nodes[slot].stat, captured.stat) ||
		   held_tree_identity(nodes[slot].stat) != captured.creation.identity {
			return engine_refuse(.Identity)
		}
	}
	return source_walk_recheck_impl(o, nodes, checked, c)
}

@(private)
source_walk_measure_impl :: proc(o: ^Source_Walk_Owner, nodes: ^Source_Walk_Nodes, files: ^Source_Walk_Files,
                                 result: ^Engine_Stage_Copy, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	result.root = held_tree_identity(nodes[.App].stat).id
	for slot in Source_Copy_Slot {
		if slot <= .App do continue
		index := int(slot) - int(Source_Copy_Slot.App) - 1
		spec := held_tree_spec(source_copy_tree_slot(slot))
		node := &nodes[slot]
		member := dd.Member{name = spec.path, role = spec.role, mode = transmute(u16)node.stat.st_mode & 0o777}
		#partial switch spec.kind {
		case .Directory: member.kind = .Directory
		case .Plist: member.kind = .Plist
		case .Icon: member.kind = .Icon
		case .Executable: member.kind = .Executable
		case: return engine_refuse(.Membership)
		}
		if member.kind != .Directory {
			if out := source_walk_recheck_impl(&o._copy, nodes, checked, c); engine_bad(out) do return out
			request := source_copy_file_request(&o._copy, slot)
			if pin, full := request.expected.(Held_File_Pin); !full || pin.id == {} {
				return engine_refuse(.Pin)
			}
			failure: Held_File_Failure
			got: Held_File_Observation
			err: Held_File_Error
			parent := source_walk_parent(&o._copy, nodes, slot)
			when checked {
				got, err = read_file(c, parent, node.fd, request, o._read._allocator, &failure)
			} else {
				got, err = observe_held_file(parent, node.fd, request, o._read._allocator, &failure)
			}
			if err == .Cleanup do return source_copy_error(source_copy_file_error(failure.primary), .IO)
			if err != .None do return source_copy_error(source_copy_file_error(err))
			// Take ownership before the following full structural recheck.
			files[slot] = got
			got = {}
			if out := source_walk_recheck_impl(&o._copy, nodes, checked, c); engine_bad(out) do return out
			observed := &files[slot]
			member.length, member.digest = observed.pin.content.length, observed.pin.content.digest
			bytes := observed.bytes
			original := o._second.files[index]
			if out := source_walk_compare(&o._copy, bytes, original, checked, c); engine_bad(out) do return out
			if member.kind == .Executable {
				when checked {
					valid, err := local.release_valid_image_checked(bytes, {c, read_veto})
					if err != .None do return engine_refuse(err)
					if !valid do return engine_refuse(.Image)
				} else {
					if !local.release_valid_image(bytes) do return engine_refuse(.Image)
				}
			}
			result.files[index] = bytes
		}
		if member != o._read._stage.members[index] do return engine_refuse(.Stale)
		result.members[index] = member
	}
	return source_walk_recheck_impl(&o._copy, nodes, checked, c)
}

@(private = "file")
source_walk_current :: proc(o: ^Source_Copy_Owner, $checked: bool, c: ^Read_Checks, force := false) -> Engine_Outcome {
	when checked {
		if out := read_check(c, 1, force); engine_bad(out) do return out
		c.checking = true
	}
	out := source_copy_current(o, .Forward)
	when checked {
		c.checking = false
		if !engine_bad(out) do return read_tick(c, 0)
	}
	return out
}

@(private)
source_walk_compare :: proc(o: ^Source_Copy_Owner, bytes, original: []u8, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	if len(bytes) != len(original) do return engine_refuse(.Stale)
	for at := 0; at < len(bytes); {
		force := false
		when checked {
			// Charge both operands across the original current checkpoints.
			force = at != 0 && at % (int(READ_FILE_BYTE_LIMIT) / 2) == 0
		}
		if out := source_walk_current(o, checked, c, force); engine_bad(out) do return out
		end := at + min(SOURCE_COPY_COMPARE_CHUNK, len(bytes) - at)
		when checked {
			for offset := at; offset < end; {
				if out := read_tick(c, 1); engine_bad(out) do return out
				next := offset + min(SOURCE_COPY_COMPARE_CHUNK / 2, end - offset)
				if !slice.equal(bytes[offset:next], original[offset:next]) do return engine_refuse(.Stale)
				offset = next
				if out := read_tick(c, 0); engine_bad(out) do return out
			}
		} else {
			if !slice.equal(bytes[at:end], original[at:end]) do return engine_refuse(.Stale)
		}
		at = end
	}
	return engine_ok()
}

@(private = "file")
source_walk_measure_ready :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner) -> Engine_Outcome {
	if c == nil || c.failure == nil || c.stopped || c.checking || engine_bad(c.failure^) {
		return read_stop(c, engine_refuse(.Authority))
	}
	if o == nil || o._self != o || !o._ready || o._closed || o._custody.current == nil || c.boundary != o._boundary {
		return read_stop(c, engine_refuse(.Authority))
	}
	return engine_ok()
}

// lifetime: the copy, independently opened nodes and c borrow through the
// entire pass. All nested checks use that same progress latch.
@(private)
source_walk_recheck_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> Engine_Outcome {
	if out := source_walk_measure_ready(c, o); engine_bad(out) do return out
	if nodes == nil do return read_stop(c, engine_refuse(.Authority))
	out := source_walk_recheck_impl(o, nodes, true, c)
	return read_stop(c, out) if engine_bad(out) else out
}

// lifetime: the copy and c borrow synchronously. On success the caller owns
// the returned descriptors and must release them before ending copy custody.
@(private)
source_walk_open_nodes_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner) -> (Source_Walk_Nodes, Engine_Outcome) {
	if out := source_walk_measure_ready(c, o); engine_bad(out) do return {}, out
	nodes: Source_Walk_Nodes
	out := source_walk_open_nodes_impl(o, &nodes, true, c)
	if !engine_bad(out) do return nodes, out
	// Record the operation failure before releasing any acquired descriptors.
	out = read_stop(c, out)
	if cleanup := source_walk_release_nodes(&nodes); cleanup != .None {
		out = read_stop(c, source_copy_error(.None, cleanup))
	}
	return {}, out
}

// lifetime: the copy, original source and nodes stay live and immutable
// through this call. The caller owns the returned files and their allocator
// must outlive release. Result bytes borrow from those files until release.
@(private)
source_walk_measure_checked :: proc(
	c: ^Read_Checks, o: ^Source_Walk_Owner, nodes: ^Source_Walk_Nodes,
) -> (Engine_Stage_Copy, Source_Walk_Files, Engine_Outcome) {
	if o == nil do return {}, {}, read_stop(c, engine_refuse(.Authority))
	if out := source_walk_measure_ready(c, &o._copy); engine_bad(out) do return {}, {}, out
	if nodes == nil || o._second == nil {
		return {}, {}, read_stop(c, engine_refuse(.Authority))
	}
	result: Engine_Stage_Copy
	files: Source_Walk_Files
	out := source_walk_measure_impl(o, nodes, &files, &result, true, c)
	if !engine_bad(out) do return result, files, out
	out = read_stop(c, out)
	if cleanup := source_walk_release_files(&files); cleanup != .None {
		out = read_stop(c, source_copy_error(.None, cleanup))
	}
	return {}, {}, out
}

@(private)
source_walk_release_nodes :: proc(nodes: ^Source_Walk_Nodes) -> dd.Error {
	cleanup := dd.Error.None
	for i := len(nodes) - 1; i >= 0; i -= 1 {
		node := &nodes[Source_Copy_Slot(i)]
		if node.open && posix.close(node.fd) != .OK do cleanup = .IO
		node^ = {}
	}
	return cleanup
}

@(private)
source_walk_release_files :: proc(files: ^Source_Walk_Files) -> dd.Error {
	cleanup := dd.Error.None
	for i := len(files) - 1; i >= 0; i -= 1 {
		if destroy_held_file(&files[Source_Copy_Slot(i)]) != .None do cleanup = .IO
	}
	return cleanup
}
