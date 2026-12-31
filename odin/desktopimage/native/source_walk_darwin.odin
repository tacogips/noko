#+build darwin
package imagenative

import image ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:slice"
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

@(private = "file")
Source_Walk_Nodes :: [Source_Copy_Slot]Held_Tree_Node

@(private = "file")
source_walk_parent :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, slot: Source_Copy_Slot) -> posix.FD {
	return o._parent if slot == .Candidate else nodes[source_copy_parent_slot(slot)].fd
}

// Fresh directory positions on the independently opened route. Within the
// candidate the fixed unsigned slot table admits every entry exactly once.
@(private = "file")
source_walk_list :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes, parent: Source_Copy_Slot) -> Engine_Outcome {
	scan: posix.FD
	for {
		scan = posix.openat(nodes[parent].fd, ".", SOURCE_COPY_OPEN_DIR)
		if scan >= 0 do break
		if posix.errno() != .EINTR do return source_copy_error(.IO)
	}
	stream: posix.DIR
	for {
		stream = posix.fdopendir(scan)
		if stream != nil do break
		if posix.errno() != .EINTR do return source_copy_error(.IO, .IO if posix.close(scan) != .OK else .None)
	}
	seen: [Source_Copy_Slot]bool
	err: dd.Error
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.errno() == .EINTR do continue
			if posix.errno() != .NONE do err = .IO
			break
		}
		n := int(entry.d_namelen)
		if n < 1 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
		   entry.d_name[n] != 0 {
			err = .Membership
			break
		}
		// lifetime: the name borrows the current dirent until the next read.
		name := string(entry.d_name[:n])
		if name == "." || name == ".." do continue
		matched := false
		for slot in Source_Copy_Slot {
			if slot == .Candidate || source_copy_parent_slot(slot) != parent ||
			   name != string(source_copy_leaf(o, slot)) {
				continue
			}
			if seen[slot] || u64(entry.d_ino) != o._nodes[slot].creation.identity.id.inode do break
			seen[slot], matched = true, true
			break
		}
		if !matched {
			err = .Membership
			break
		}
	}
	if err == .None {
		for slot in Source_Copy_Slot {
			if slot != .Candidate && source_copy_parent_slot(slot) == parent && !seen[slot] {
				err = .Membership
				break
			}
		}
	}
	return source_copy_error(err, .IO if posix.closedir(stream) != .OK else .None)
}

@(private = "file")
source_walk_edges :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> dd.Error {
	root: posix.stat_t
	if err := held_tree_fd_stat(o._parent, &root); err != .None do return err
	if !held_tree_stable(root, o._parent_stat) do return .Identity
	for slot in Source_Copy_Slot {
		node := &nodes[slot]
		held, named: posix.stat_t
		if err := held_tree_fd_stat(node.fd, &held); err != .None do return err
		if err := held_tree_named(source_walk_parent(o, nodes, slot), source_copy_leaf(o, slot), &named); err != .None {
			return err
		}
		if !held_tree_stable(node.stat, held) || !held_tree_stable(held, named) do return .Identity
	}
	return .None
}

@(private = "file")
source_walk_recheck :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> Engine_Outcome {
	if now := source_copy_current(o, .Forward); engine_bad(now) do return now
	if err := source_walk_edges(o, nodes); err != .None do return source_copy_error(err)
	if outer := source_copy_list(o, .Candidate, true); engine_bad(outer) do return outer
	for slot in Source_Copy_Slot {
		scope := source_copy_scope(o, slot)
		ticket := source_copy_ticket(o, slot, scope)
		pin := &o._nodes[slot].creation
		got, fail := held_metadata_reobserve(nodes[slot].fd, scope, ticket, nil)
		if fail != {} do return source_copy_error(fail.primary, fail.cleanup)
		if err := held_metadata_compare(&got, scope, pin.identity.id, .Creation_Pin, pin, ticket, {}); err != .None {
			return source_copy_error(err)
		}
		if scope.kind == .Directory {
			if out := source_walk_list(o, nodes, slot); engine_bad(out) do return out
		}
	}
	return source_copy_error(source_walk_edges(o, nodes))
}

@(private = "file")
source_walk_open_nodes :: proc(o: ^Source_Copy_Owner, nodes: ^Source_Walk_Nodes) -> Engine_Outcome {
	for slot in Source_Copy_Slot {
		if now := source_copy_current(o, .Forward); engine_bad(now) do return now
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
		err := held_tree_open_node(&nodes[slot], source_walk_parent(o, nodes, slot), source_copy_leaf(o, slot),
		                          source_copy_kind(slot) == .Directory, mode, id, posix.geteuid(), held_tree_limit(spec.kind))
		if err != .None do return source_copy_error(err)
		if !held_tree_stable(nodes[slot].stat, captured.stat) ||
		   held_tree_identity(nodes[slot].stat) != captured.creation.identity {
			return engine_refuse(.Identity)
		}
	}
	return source_walk_recheck(o, nodes)
}

@(private = "file")
source_walk_measure :: proc(o: ^Source_Walk_Owner, nodes: ^Source_Walk_Nodes,
                            result: ^Engine_Stage_Copy) -> Engine_Outcome {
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
			if out := source_walk_recheck(&o._copy, nodes); engine_bad(out) do return out
			request := source_copy_file_request(&o._copy, slot)
			if pin, full := request.expected.(Held_File_Pin); !full || pin.id == {} {
				return engine_refuse(.Pin)
			}
			failure: Held_File_Failure
			got, err := observe_held_file(source_walk_parent(&o._copy, nodes, slot), node.fd, request,
			                             o._read._allocator, &failure)
			if err == .Cleanup do return source_copy_error(source_copy_file_error(failure.primary), .IO)
			if err != .None do return source_copy_error(source_copy_file_error(err))
			o._files[slot] = got
			got = {}
			if out := source_walk_recheck(&o._copy, nodes); engine_bad(out) do return out
			observed := &o._files[slot]
			member.length, member.digest = observed.pin.content.length, observed.pin.content.digest
			bytes := observed.bytes
			original := o._second.files[index]
			if len(bytes) != len(original) do return engine_refuse(.Stale)
			for at := 0; at < len(bytes); {
				if now := source_copy_current(&o._copy, .Forward); engine_bad(now) do return now
				end := at + min(SOURCE_COPY_COMPARE_CHUNK, len(bytes) - at)
				if !slice.equal(bytes[at:end], original[at:end]) do return engine_refuse(.Stale)
				at = end
			}
			if member.kind == .Executable && !local.release_valid_image(bytes) do return engine_refuse(.Image)
			result.files[index] = bytes
		}
		if member != o._read._stage.members[index] do return engine_refuse(.Stale)
		result.members[index] = member
	}
	return source_walk_recheck(&o._copy, nodes)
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
