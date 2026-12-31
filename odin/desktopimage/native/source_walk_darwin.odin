#+build darwin
package imagenative

import image ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:sys/posix"

// Keep this owner at a fixed address. The host supplies the authenticated
// current check for the consumed boundary, and independent containment
// permission. Inherited descriptors, host state and input storage are borrowed
// until close. The host must keep input storage immutable and calls serialized.
Source_Walk_Owner :: struct {
	_self: ^Source_Walk_Owner,
	_read: Source_Read_Owner,
	_copy: Source_Copy_Owner,
	_parent: posix.FD,
	_layout: image.Inventory_Layout,
	_containment: proc(rawptr, Engine_Boundary) -> Engine_Outcome,
	_second: ^local.Release_Source,
	_files: [Source_Copy_Slot]Held_File_Observation,
	_failure, _contained, _closed: Engine_Outcome,
	_active, _walked: bool,
}

@(private = "file")
source_walk_id_leaf :: proc(buffer: []u8, prefix: string, id: dd.ID) -> string {
	at := copy(buffer, prefix)
	hex := "0123456789abcdef"
	for b in id {
		buffer[at], buffer[at+1] = hex[b >> 4], hex[b & 15]
		at += 2
	}
	return string(buffer[:at])
}

@(private = "file")
source_walk_paths :: proc(parent: string, input: ^Engine_Input) -> bool {
	candidate_buf, work_buf: [MAX_TOOL_PATH]u8
	prefix := parent
	if parent == "/" do prefix = ""
	at := copy(candidate_buf[:], prefix)
	copy(work_buf[:], prefix)
	candidate_leaf: [len("candidate-") + 32]u8
	work_leaf: [len("work-") + 32]u8
	candidate := source_walk_id_leaf(candidate_leaf[:], "candidate-", input.grant.attempt)
	work := source_walk_id_leaf(work_leaf[:], "work-", input.grant.nonce)
	if at > len(candidate_buf) - 1 - len(candidate) || at > len(work_buf) - 1 - len(work) {
		return false
	}
	candidate_buf[at], work_buf[at] = '/', '/'
	n := copy(candidate_buf[at+1:], candidate)
	m := copy(work_buf[at+1:], work)
	candidate_path, work_path := string(candidate_buf[:at+1+n]), string(work_buf[:at+1+m])
	p := input.paths
	return tool_child(p.source, candidate_path, "SOURCE") && tool_child(p.app, p.source, dd.BUNDLE_NAME) &&
	       tool_child(p.dmg, candidate_path, input.asset) && tool_child(p.zip, work_path, "archive.zip") &&
	       tool_child(p.entitlements, work_path, "empty.plist") && tool_child(p.mountpoint, work_path, "mount")
}

// Admission creates no scratch and does not consume authority. The host
// verifies the roots, retains the authenticated baseline through close and
// binds its other effects independently.
source_walk_open :: proc(o: ^Source_Walk_Owner, workspace, store, parent: posix.FD,
                         projection: ^Approval_Projection, baseline: ^local.Release_Baseline, input: ^Engine_Input, data: rawptr,
                         current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
                         containment: proc(rawptr, Engine_Boundary) -> Engine_Outcome) -> Engine_Outcome {
	if o == nil || o._self != nil || input == nil || projection == nil ||
	   current == nil || containment == nil || parent < 0 {
		return engine_refuse(.Authority)
	}
	if _, checked := engine_input(input, .Produce); engine_bad(checked) do return checked
	if !source_walk_paths(projection.parent.path, input) do return engine_refuse(.Identity)
	stat: posix.stat_t
	if err := held_tree_fd_stat(parent, &stat); err != .None do return source_copy_error(err)
	if held_tree_identity(stat).id != input.grant.parent || stat.st_uid != posix.geteuid() ||
	   transmute(u16)stat.st_mode != 0o040700 || stat.st_flags != 0 {
		return engine_refuse(.Identity)
	}
	o._self = o
	if out := source_read_open(&o._read, workspace, store, projection, baseline, input, data, current); engine_bad(out) {
		o._failure, o._closed = out, out
		return out
	}
	o._parent, o._containment, o._layout = parent, containment, input.authority.policy.app_layout
	o._failure = engine_ok()
	return engine_ok()
}

@(private = "file")
source_walk_fence :: proc(o: ^Source_Walk_Owner, out: Engine_Outcome) -> Engine_Outcome {
	if !engine_bad(o._failure) do o._failure = out
	if o._failure.cleanup == .None do o._failure.cleanup = out.cleanup
	if out.status == .Unknown || o._failure.cleanup != .None do o._failure.status = .Unknown
	return engine_normalize(o._failure)
}

@(private = "file")
source_walk_enter :: proc(o: ^Source_Walk_Owner, b: Engine_Boundary) -> Engine_Outcome {
	if o == nil || o._self != o do return engine_refuse(.Authority)
	if engine_bad(o._failure) do return o._failure
	if o._closed.status != .Invalid || o._contained.status != .Invalid || o._active || b.grant != o._read._grant {
		return source_walk_fence(o, engine_refuse(.Authority))
	}
	o._active = true
	return engine_ok()
}

@(private = "file")
source_walk_custody :: proc(data: rawptr, b: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	o := (^Source_Walk_Owner)(data)
	if o == nil || o._self != o || !o._active || b.grant != o._read._grant ||
	   b.step != .Private_Copy || o._closed.status != .Invalid {
		return engine_refuse(.Authority)
	}
	if purpose == .Containment do return engine_normalize(o._containment(o._read._data, b))
	if engine_bad(o._failure) do return o._failure
	grant, now, out := o._read._current(o._read._data, b)
	if engine_bad(out) do return source_walk_fence(o, out)
	if engine_bad(o._failure) do return o._failure
	if grant != b.grant || now == 0 || now < o._read._clock {
		return source_walk_fence(o, engine_refuse(.Authority))
	}
	if now >= b.grant.deadline || now >= o._read._deadline {
		return source_walk_fence(o, engine_refuse(.Timeout))
	}
	o._read._clock = now
	return engine_ok()
}

// These three callbacks take the same borrowed owner as Engine_Effects.data.
// A host with a larger session can forward from its own data to this owner.
source_walk_read_source :: proc(data: rawptr, b: Engine_Boundary,
                                expected: ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome) {
	o := (^Source_Walk_Owner)(data)
	if out := source_walk_enter(o, b); engine_bad(out) do return nil, out
	defer o._active = false
	s, out := source_read(&o._read, b, expected)
	if engine_bad(out) || engine_bad(o._failure) do return nil, source_walk_fence(o, out)
	if b.step == .Source_Recheck do o._second = s
	return s, engine_ok()
}

source_walk_copy_source :: proc(data: rawptr, b: Engine_Boundary, s: ^local.Release_Source) -> Engine_Outcome {
	o := (^Source_Walk_Owner)(data)
	if out := source_walk_enter(o, b); engine_bad(out) do return out
	defer o._active = false
	if o._copy._self != nil || s == nil || s != o._second {
		return source_walk_fence(o, engine_refuse(.Authority))
	}
	if out := source_read_copy_gate(&o._read, b, s); engine_bad(out) || engine_bad(o._failure) {
		return source_walk_fence(o, out)
	}
	req := Source_Copy_Request{b, s.build, s.bundle, &o._read._stage,
	                          o._read._expected.revision, o._layout, o._read._allocator}
	// lifetime: the owner and its host data stay live through containment.
	out := source_copy_create(&o._copy, o._parent, req, s, {o, source_walk_custody})
	if engine_bad(out) do return source_walk_fence(o, out)
	return engine_ok()
}

@(private)
Source_Walk_Nodes :: [Source_Copy_Slot]Held_Tree_Node

@(private)
source_walk_parent :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, slot: Source_Copy_Slot) -> posix.FD {
	return o._parent if slot == .Candidate else nodes[source_copy_parent_slot(slot)].fd
}

@(private)
source_walk_list :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, parent: Source_Copy_Slot) -> Engine_Outcome {
	return source_walk_list_impl(o, nodes, parent, false, nil)
}

@(private)
source_walk_edges :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> dd.Error {
	return source_walk_edges_impl(o, nodes, false, nil)
}

@(private = "file")
source_walk_recheck :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> Engine_Outcome {
	return source_walk_recheck_impl(o, nodes, false, nil)
}

@(private = "file")
source_walk_open_nodes :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> Engine_Outcome {
	return source_walk_open_nodes_impl(o, nodes, false, nil)
}

@(private = "file")
source_walk_measure :: proc(o: ^Source_Walk_Owner, nodes: ^Source_Walk_Nodes,
                            result: ^Engine_Stage_Copy) -> Engine_Outcome {
	return source_walk_measure_impl(o, nodes, &o._files, result, false, nil)
}

source_walk_stage_copy :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Stage_Copy, Engine_Outcome) {
	o := (^Source_Walk_Owner)(data)
	if out := source_walk_enter(o, b); engine_bad(out) do return {}, out
	defer o._active = false
	if o._walked || !o._copy._ready || b != o._copy._boundary {
		return {}, source_walk_fence(o, engine_refuse(.Authority))
	}
	nodes: Source_Walk_Nodes
	result: Engine_Stage_Copy
	out := source_walk_open_nodes(&o._copy, &nodes)
	if !engine_bad(out) do out = source_walk_measure(o, &nodes, &result)
	if !engine_bad(out) do out = source_read_final(&o._read, b, o._second)
	if !engine_bad(out) do out = source_walk_recheck(&o._copy, &nodes)
	for i := len(nodes) - 1; i >= 0; i -= 1 {
		node := &nodes[Source_Copy_Slot(i)]
		if node.open && posix.close(node.fd) != .OK {
			if out.cleanup == .None do out.cleanup = .IO
			out.status = .Unknown
		}
	}
	if !engine_bad(out) do out = source_copy_check(&o._copy, .Forward)
	if !engine_bad(out) do out = source_copy_current(&o._copy, .Forward)
	if !engine_bad(out) do out = source_copy_error(source_copy_edges(&o._copy))
	if engine_bad(out) || engine_bad(o._failure) do return {}, source_walk_fence(o, out)
	o._walked = true
	return result, engine_ok()
}

// Use containment from engine cleanup even when its Engine_Set is zero.
// The engine's borrowed results remain alive until the host calls close.
source_walk_contain :: proc(o: ^Source_Walk_Owner) -> Engine_Outcome {
	if o == nil || o._self == nil do return engine_ok()
	if o._self != o do return engine_refuse(.Authority)
	if o._active do return source_walk_fence(o, engine_refuse(.Authority))
	if o._contained.status != .Invalid do return o._contained
	if o._closed.status != .Invalid do return engine_refuse(.Authority)
	o._active = true
	defer o._active = false
	o._contained = source_copy_contain(&o._copy)
	return o._contained
}

// Release retained observations and handles without removing the tree.
source_walk_close :: proc(o: ^Source_Walk_Owner) -> Engine_Outcome {
	if o == nil || o._self == nil do return engine_ok()
	if o._self != o do return engine_refuse(.Authority)
	if o._active do return source_walk_fence(o, engine_refuse(.Authority))
	if o._closed.status != .Invalid do return o._closed
	o._active = true
	defer o._active = false
	out := source_copy_close(&o._copy)
	for slot in Source_Copy_Slot {
		if destroy_held_file(&o._files[slot]) != .None && out.cleanup == .None do out.cleanup = .IO
	}
	read := source_read_close(&o._read)
	o._second = nil
	if out.cleanup == .None do out.cleanup = read.cleanup
	if out.cleanup != .None do out.status = .Unknown
	o._closed = engine_normalize(out)
	return o._closed
}
