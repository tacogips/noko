#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"

@(private = "file")
SOURCE_COPY_COMPARE_POLL_DISTANCE :: 8 * SOURCE_COPY_COMPARE_CHUNK

@(private = "file")
source_copy_read_ready :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner, slot: Source_Copy_Slot, file_only: bool) -> Engine_Outcome {
	if c == nil || c.failure == nil || c.stopped || c.checking || engine_bad(c.failure^) {
		return read_stop(c, engine_refuse(.Authority))
	}
	if o == nil || o._self != o || o._closed || c.boundary != o._boundary || o._custody.current == nil {
		return read_stop(c, engine_refuse(.Authority))
	}
	if slot < .Candidate || slot > .Icon || (file_only && source_copy_kind(slot) != .File) {
		return read_stop(c, engine_refuse(.Invalid))
	}
	if !o._nodes[slot].owned || !o._nodes[slot].open {
		return read_stop(c, source_copy_error(.Recovery_Required))
	}
	return engine_ok()
}

// lifetime: c, the stationary owner, its pins and descriptors, and the
// immutable comparison bytes borrow through this call. The allocator must
// outlive any first observation retained by the owner.
@(private)
source_copy_observe_checked :: proc(
	c: ^Read_Checks, o: ^Source_Copy_Owner, slot: Source_Copy_Slot, bytes: []u8, allocator: mem.Allocator,
) -> Engine_Outcome {
	if ready := source_copy_read_ready(c, o, slot, true); engine_bad(ready) do return ready
	out := source_copy_observe_impl(o, slot, bytes, allocator, true, c)
	return read_stop(c, out) if engine_bad(out) else out
}

// lifetime: c and the stationary owner borrow through this call. The owner
// still owns every acquired descriptor, including a partially checked reopen.
@(private)
source_copy_reopen_checked :: proc(c: ^Read_Checks, o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Engine_Outcome {
	if ready := source_copy_read_ready(c, o, slot, false); engine_bad(ready) do return ready
	out := source_copy_reopen_impl(o, slot, true, c)
	return read_stop(c, out) if engine_bad(out) else out
}

@(private = "file")
source_copy_read_check :: proc(o: ^Source_Copy_Owner, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	when checked {
		return source_copy_check_checked(c, o)
	} else {
		return source_copy_check(o, .Forward)
	}
}

@(private)
source_copy_observe_impl :: proc(
	o: ^Source_Copy_Owner, slot: Source_Copy_Slot, bytes: []u8, allocator: mem.Allocator, $checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	if before := source_copy_read_check(o, checked, c); engine_bad(before) do return before
	failure: Held_File_Failure
	got: Held_File_Observation
	err: Held_File_Error
	parent, fd := source_copy_parent_fd(o, slot), o._nodes[slot].fd
	request := source_copy_file_request(o, slot)
	when checked {
		got, err = read_file(c, parent, fd, request, allocator, &failure)
	} else {
		got, err = observe_held_file(parent, fd, request, allocator, &failure)
	}
	if err != .None {
		if err == .Cleanup do return source_copy_error(source_copy_file_error(failure.primary), .IO)
		return source_copy_error(source_copy_file_error(err))
	}

	saved := &o._files[slot]
	readback := got.bytes
	// Register the first full pin and its allocation before another check.
	// On a checked reread keep the original observation and compare the
	// freshly read bytes, then release scratch even if comparison stops.
	if !checked || saved.pin.id == {} {
		saved^ = got
		got = {}
	}
	out := source_copy_compare_readback(o, readback, bytes, checked, c)
	when checked {
		if destroy_held_file(&got) != .None {
			if !engine_bad(out) do return source_copy_error(.None, .IO)
			if out.cleanup == .None do out.cleanup = .IO
			out.status = .Unknown
			return out
		}
	}
	if engine_bad(out) do return out
	return source_copy_read_check(o, checked, c)
}

@(private = "file")
source_copy_compare_readback :: proc(
	o: ^Source_Copy_Owner, readback, bytes: []u8, $checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	if len(readback) != len(bytes) do return engine_refuse(.Stale)
	for offset := 0; offset < len(bytes); {
		count := SOURCE_COPY_COMPARE_CHUNK
		current_due := true
		when checked {
			count = SOURCE_COPY_COMPARE_CHUNK / 2
			current_due = offset % SOURCE_COPY_COMPARE_CHUNK == 0
			// Count bytes in both operands. An earlier custody callback
			// supplies no clock sample and cannot refill this budget.
			force := offset != 0 && offset % SOURCE_COPY_COMPARE_POLL_DISTANCE == 0
			if before := read_check(c, 1, force); engine_bad(before) do return before
		}
		if current_due {
			when checked { c.checking = true }
			now := source_copy_current(o, .Forward)
			when checked { c.checking = false }
			if engine_bad(now) do return now
			when checked {
				if after := read_tick(c, 0); engine_bad(after) do return after
			}
		}
		end := offset + min(count, len(bytes) - offset)
		if string(readback[offset:end]) != string(bytes[offset:end]) do return engine_refuse(.Stale)
		offset = end
		when checked {
			if after := read_tick(c, 0); engine_bad(after) do return after
		}
	}
	return engine_ok()
}

@(private)
source_copy_reopen_impl :: proc(
	o: ^Source_Copy_Owner, slot: Source_Copy_Slot, $checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	if before := source_copy_read_check(o, checked, c); engine_bad(before) do return before
	node := &o._nodes[slot]
	when checked {
		if before := read_tick(c, 1); engine_bad(before) do return before
	}
	if err := source_copy_close_node(node); err != .None do return source_copy_error(err, err)
	if !read_tree_progress(checked, c, 0) do return source_copy_error(.Invalid, unknown = true)

	leaf := source_copy_leaf(o, slot)
	parent := source_copy_parent_fd(o, slot)
	directory := source_copy_kind(slot) == .Directory
	opened: Held_Tree_Node
	err := held_tree_open_node_impl(&opened, parent, leaf, directory, transmute(u16)node.stat.st_mode & 0o777,
		node.creation.identity.id, posix.geteuid(), held_tree_limit(held_tree_spec(source_copy_tree_slot(slot)).kind), checked, c)
	if opened.open do node.fd, node.open = opened.fd, true
	if err != .None do return source_copy_error(err, unknown = true)
	if slot == .Candidate do o._tree.root = node.fd
	return source_copy_read_check(o, checked, c)
}
