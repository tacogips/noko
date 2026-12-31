#+build darwin
#+vet explicit-allocators

package imagenative

import "core:mem"
import "core:strings"
import "core:sys/posix"
import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

Tool_Operand_Slot :: enum {
	Parent, Set, Work, Source, Mount, DMG, ZIP, Entitlements, Checksum, Manifest,
	App, Contents, Ticket, Plist, MacOS, CLI, Main, Storage, Resources, Icon, Signature, Seal,
}

Tool_Operand_Pin :: struct {
	stat: Held_File_Stamp,
	creation: Held_Metadata_Pin,
	file: Held_File_Pin,
	ticket: Held_Metadata_Ticket_Value, // directory attribute, if selected and present
}

// Other release-parent entries are independently retained, outside the tool
// tree. The owned Set and Work slots are supplied separately.
Tool_Operand_Sibling :: struct {
	leaf: string,
	stat: Held_File_Stamp,
}

Tool_Operand_Pins :: struct {
	nodes: [Tool_Operand_Slot]Tool_Operand_Pin,
	// Retained by the creator before the release request can name its inode.
	// An empty scope and empty Parent creation pin select proven absence.
	parent_creation_scope: Held_Metadata_Scope,
	siblings: []Tool_Operand_Sibling,
	underlying_mount: posix.FD, // required when the private empty directory is overmounted
	frozen_app: dd.Digest,
	mounted_app: dd.Root_ID,
	mounted_pins: Held_Tree_Mount_Pins,
}

@(private)
Tool_Operand_Node :: struct {
	path, leaf, scope_slot: string,
	parent: Tool_Operand_Slot,
	mode: u16,
	directory, open: bool,
	fd: posix.FD,
	pin: Tool_Operand_Pin,
}

@(private)
Tool_Held_Operands :: struct {
	nodes: [Tool_Operand_Slot]Tool_Operand_Node,
	siblings: []Tool_Operand_Sibling,
	layout: di.Inventory_Layout,
	stage: dd.Bundle,
	frozen: dd.Digest,
	mount_pins: Held_Tree_Mount_Pins,
	mount_app: dd.Root_ID,
	attachment: Attachment,
	verified: Verified_Mount,
	mount: Mount_Observation,
	prior_app: Submission_Receipt,
	keychain: Keychain_Observation,
	release_route: Tool_Open_Route,
	parent_creation_scope: Held_Metadata_Scope,
	allocator: mem.Allocator,
}

@(private)
tool_dup :: proc(fd: posix.FD) -> posix.FD {
	for {
		copy := posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, i32(10)))
		if copy >= 0 || posix.errno() != .EINTR do return copy
	}
}

@(private)
tool_operands_close :: proc(held: ^Tool_Held_Operands) -> dd.Error {
	status := dd.Error.None
	for index := len(held.nodes)-1; index >= 0; index -= 1 {
		node := &held.nodes[Tool_Operand_Slot(index)]
		if node.open && posix.close(node.fd) != .OK do status = .IO
		node.open = false
	}
	if tool_route_close(&held.release_route) != .None do status = .IO
	return status
}

@(private)
tool_id_hex :: proc(id: dd.ID, bytes: ^[32]u8) -> string {
	digits := "0123456789abcdef"
	for b, i in id {
		bytes[2*i], bytes[2*i+1] = digits[b >> 4], digits[b & 15]
	}
	return string(bytes[:])
}

@(private)
tool_operand_path :: proc(node: ^Tool_Operand_Node, parts: []string, allocator: mem.Allocator) -> dd.Error {
	length := 0
	for part in parts {
		if len(part) > MAX_TOOL_PATH-length do return .Bounds
		length += len(part)
	}
	path, err := strings.concatenate(parts, allocator)
	if err != .None do return .Allocation
	if !tool_path_valid(path) do return .Identity
	node.path, node.leaf = path, path[strings.last_index_byte(path, '/')+1:]
	return .None
}

@(private)
tool_operand_paths :: proc(held: ^Tool_Held_Operands, g: Engine_Grant, parent, asset: string,
	a: mem.Allocator,
) -> dd.Error {
	nodes := &held.nodes
	if e := tool_operand_path(&nodes[.Parent], {parent}, a); e != .None do return e
	attempt, nonce: [32]u8
	prefix := "/copy-" if g.operation == .Handoff else "/candidate-"
	if e := tool_operand_path(&nodes[.Set], {parent, prefix, tool_id_hex(g.attempt, &attempt)}, a); e != .None do return e
	if e := tool_operand_path(&nodes[.Work], {parent, "/work-", tool_id_hex(g.nonce, &nonce)}, a); e != .None do return e
	nodes[.Parent].mode, nodes[.Parent].directory = 0o700, true
	nodes[.Set].mode, nodes[.Set].directory = 0o700, true
	nodes[.Work].mode, nodes[.Work].directory = 0o700, true
	for slot in Tool_Operand_Slot {
		if slot <= .Work do continue
		node := &nodes[slot]
		name: string
		node.mode = 0o600
		#partial switch slot {
		case .Source, .Mount:
			node.directory, node.mode = true, 0o700
			node.parent = .Set if slot == .Source else .Work
			name = "SOURCE" if slot == .Source else "mount"
		case .DMG, .Checksum, .Manifest:
			node.parent = .Set
			name = asset if slot == .DMG else ENGINE_MANIFEST_NAME
			if slot == .Checksum {
				checksum, err := strings.concatenate({asset, ENGINE_CHECKSUM_SUFFIX}, a)
				if err != .None do return .Allocation
				name = checksum
			}
		case .ZIP, .Entitlements:
			node.parent = .Work
			name = "archive.zip" if slot == .ZIP else "empty.plist"
		case:
			s := Held_Tree_Slot(int(slot)-int(Tool_Operand_Slot.App))
			spec := held_tree_spec(s)
			node.parent = .Source if s == .App else Tool_Operand_Slot(int(Tool_Operand_Slot.App)+int(spec.parent))
			node.mode, node.directory, name = spec.mode, spec.kind == .Directory, string(spec.leaf)
		}
		if !engine_leaf(name) do return .Identity
		if e := tool_operand_path(node, {nodes[node.parent].path, "/", name}, a); e != .None do return e
	}
	for &node, slot in nodes {
		if slot == .Parent do continue
		root := tool_operand_scope_root(slot)
		node.scope_slot = node.path[len(nodes[root].path)+1:]
	}
	return .None
}

@(private)
tool_operand_scope_root :: proc(slot: Tool_Operand_Slot) -> Tool_Operand_Slot {
	#partial switch slot {
	case .Parent, .Set, .Work: return .Parent
	case .Mount, .ZIP, .Entitlements: return .Work
	case: return .Set
	}
}

@(private)
tool_operand_scope :: proc(held: ^Tool_Held_Operands, g: Engine_Grant, slot: Tool_Operand_Slot) -> Held_Metadata_Scope {
	if slot == .Parent && held.parent_creation_scope != {} do return held.parent_creation_scope
	n := &held.nodes[slot]
	kind := Held_Metadata_Kind.Directory if n.directory else .File
	return {g.run, g.attempt, g.request, held.nodes[tool_operand_scope_root(slot)].pin.stat.id,
		held.nodes[n.parent].pin.stat.id, n.scope_slot, kind}
}

@(private)
tool_operands_present :: proc(b: Engine_Boundary, layout: di.Inventory_Layout, after: bool,
) -> [Tool_Operand_Slot]bool {
	present: [Tool_Operand_Slot]bool
	present[.Parent], present[.Set], present[.Work], present[.Mount] = true, true, true, true
	if b.grant.operation != .Produce {
		present[.DMG], present[.Checksum], present[.Manifest] = true, true, true
		return present
	}
	present[.Source], present[.Entitlements] = true, true
	for slot in Tool_Operand_Slot {
		if Tool_Operand_Slot.App <= slot && slot <= .Icon && slot != .Ticket do present[slot] = true
	}
	present[.Signature] = b.step > .Sign_Outer || (after && b.step == .Sign_Outer)
	present[.Seal] = present[.Signature]
	present[.ZIP] = b.step > .App_Zip || (after && b.step == .App_Zip)
	present[.DMG] = b.step > .Create_Dmg || (after && b.step == .Create_Dmg)
	present[.Ticket] = layout.ticket == .Separate_File && tool_has_app_ticket(b, after)
	return present
}

@(private)
tool_has_app_ticket :: proc(b: Engine_Boundary, after: bool) -> bool {
	return b.step > .App_Staple || (after && b.step == .App_Staple)
}

@(private)
tool_mutable_operand :: proc(i: Tool_Intent, slot: Tool_Operand_Slot, layout: di.Inventory_Layout) -> bool {
	#partial switch i.action {
	case .Sign:
		switch i.target {
		case .Storage: return slot == .Storage
		case .CLI: return slot == .CLI
		case .Main: return slot == .Main
		case .App: return slot == .Main || slot == .Signature || slot == .Seal
		case .DMG: return slot == .DMG
		case .Invalid: return false
		}
	case .Zip: return slot == .ZIP
	case .Create_Image: return slot == .DMG
	case .Staple:
		if i.target == .DMG do return slot == .DMG
		if i.target != .App do return false
		if layout.ticket == .Separate_File do return slot == .Ticket
		if layout.ticket != .Attribute || slot < .App do return false
		return held_tree_spec(Held_Tree_Slot(int(slot)-int(Tool_Operand_Slot.App))).path == layout.attribute_path
	}
	return false
}

@(private)
tool_ticket_check :: proc(held: ^Tool_Held_Operands, b: Engine_Boundary, slot: Tool_Operand_Slot, after: bool,
	value: Held_Metadata_Ticket_Value,
) -> (Held_Metadata_Ticket, Held_Metadata_Ticket_Check) {
	layout := held.layout
	if layout.ticket != .Attribute || slot < .App ||
	   held_tree_spec(Held_Tree_Slot(int(slot)-int(Tool_Operand_Slot.App))).path != layout.attribute_path {
		return {mode = .No_Ticket}, {}
	}
	node := &held.nodes[slot]
	if !tool_has_app_ticket(b, after) do return {.Forbidden, node.scope_slot, layout.attribute_name}, {}
	check := Held_Metadata_Ticket_Check{.Pinned, value} if value != {} else {.Measure, {}}
	return {.Required, node.scope_slot, layout.attribute_name}, check
}

@(private)
tool_private_mode :: proc(node: ^Tool_Operand_Node, stamp: Held_File_Stamp, device: u64) -> bool {
	mode: u16 = 0o040000 if node.directory else 0o100000
	return stamp.id.device == device && root_pin_valid(stamp.id) && stamp.uid == posix.geteuid() &&
		stamp.flags == 0 && stamp.mode == transmute(posix.mode_t)(mode | node.mode) &&
		(stamp.links > 0 if node.directory else stamp.links == 1)
}

@(private)
Tool_Dirent :: struct { leaf: string, inode: u64 }

// With only_leaf set, require one exact byte spelling. Used for pinned
// cross-volume edges where readdir describes the covered directory.
@(private)
tool_list_exact :: proc(fd: posix.FD, expected: []Tool_Dirent, only_leaf := "", siblings: []Tool_Operand_Sibling = nil) -> Engine_Outcome {
	copy := tool_open_at(fd, ".", true)
	if copy < 0 do return tool_failure(.IO)
	stream: posix.DIR
	for {
		stream = posix.fdopendir(copy)
		if stream != nil do break
		if posix.errno() != .EINTR {
			cleanup := dd.Error.IO if posix.close(copy) != .OK else .None
			return tool_failure(.IO, cleanup)
		}
	}
	primary := dd.Error.None
	count := 0
	for {
		posix.errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.errno() == .EINTR do continue
			if posix.errno() != .NONE do primary = .IO
			break
		}
		length := int(entry.d_namelen)
		if length <= 0 || length >= len(entry.d_name) ||
		   int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name))+length || entry.d_name[length] != 0 {
			primary = .IO
			break
		}
		name := string(entry.d_name[:length])
		if name == "." || name == ".." do continue
		if only_leaf != "" {
			if name == only_leaf do count += 1
			continue
		}
		matched := false
		for row in expected {
			if row.leaf == name && row.inode == u64(entry.d_ino) {
				matched = true
				break
			}
		}
		if !matched {
			for row in siblings {
				if row.leaf == name && row.stat.id.inode == u64(entry.d_ino) {
					matched = true
					break
				}
			}
		}
		if !matched {
			primary = .Membership
			break
		}
		count += 1
	}
	if primary == .None && count != (1 if only_leaf != "" else len(expected)+len(siblings)) do primary = .Membership
	return tool_failure(primary, .IO if posix.closedir(stream) != .OK else .None)
}

@(private)
tool_operand_listing :: proc(held: ^Tool_Held_Operands, slot: Tool_Operand_Slot) -> Engine_Outcome {
	node := &held.nodes[slot]
	rows: [len(Tool_Operand_Slot)]Tool_Dirent
	count := 0
	siblings := held.siblings if slot == .Parent else nil
	for sibling in siblings {
		stamp, looked := tool_operand_named(node.fd, sibling.leaf)
		if looked != .None || stamp != sibling.stat do return tool_failure(.Stale)
	}
	for child, index in held.nodes {
		if index == .Parent || child.parent != slot || !child.open do continue
		rows[count] = {child.leaf, child.pin.stat.id.inode}
		count += 1
	}
	// The work directory lists the covered mountpoint's directory entry.
	// The mounted root identity is checked separately by name and held fd.
	return tool_list_exact(node.fd, rows[:count], siblings = siblings)
}

@(private)
tool_operand_named :: proc(parent: posix.FD, leaf: string) -> (Held_File_Stamp, dd.Error) {
	bytes: [256]u8
	name := tool_c_name(leaf, &bytes)
	if name == nil do return {}, .Identity
	st: posix.stat_t
	e := held_tree_named(parent, name, &st)
	if e != .None do return {}, e
	return held_file_stamp(st), .None
}

@(private)
tool_operand_open :: proc(held: ^Tool_Held_Operands, slot: Tool_Operand_Slot,
	present: bool, covered: posix.FD,
) -> Engine_Outcome {
	node := &held.nodes[slot]
	parent := &held.nodes[node.parent]
	named, found := tool_operand_named(parent.fd, node.leaf)
	if !present {
		if found == .Membership do return engine_ok()
		return tool_failure(.Membership if found == .None else found)
	}
	if found != .None do return tool_failure(found)
	if covered >= 0 {
		node.fd = tool_dup(covered)
	} else {
		if !tool_private_mode(node, named, held.nodes[.Parent].pin.stat.id.device) do return tool_failure(.Identity)
		bytes: [256]u8
		node.fd = tool_open_at(parent.fd, tool_c_name(node.leaf, &bytes), node.directory)
	}
	if node.fd < 0 do return tool_failure(.IO)
	node.open = true
	stamp, checked := held_file_stat(node.fd)
	if checked != .None do return tool_file_failure(checked)
	if !tool_private_mode(node, stamp, held.nodes[.Parent].pin.stat.id.device) ||
	   (covered < 0 && stamp != named) {
	   return tool_failure(.Identity)
	  }
	node.pin.stat = stamp
	if covered >= 0 do return engine_ok()
	return tool_check_edge(parent.fd, node.fd, node.leaf, node.path, stamp)
}

@(private)
tool_operand_limit :: proc(slot: Tool_Operand_Slot) -> u64 {
	#partial switch slot {
	case .DMG, .ZIP: return HELD_SHA256_MAX_BYTES
	case .Entitlements: return len(EMPTY_ENTITLEMENTS)
	case .Checksum, .Manifest: return dd.MAX_RECORD_BYTES
	case:
		if slot >= .App do return held_tree_limit(held_tree_spec(Held_Tree_Slot(int(slot)-int(Tool_Operand_Slot.App))).kind)
	}
	return 0
}

@(private)
tool_operand_sync :: proc(fd: posix.FD) -> dd.Error {
	for posix.fsync(fd) != .OK {
		if posix.errno() != .EINTR do return .IO
	}
	return .None
}

@(private)
tool_operand_read :: proc(held: ^Tool_Held_Operands, b: Engine_Boundary, slot: Tool_Operand_Slot,
	prior: Tool_Operand_Pin, after, changing: bool,
) -> Engine_Outcome {
	node, parent := &held.nodes[slot], &held.nodes[held.nodes[slot].parent]
	scope := tool_operand_scope(held, b.grant, slot)
	creation_pin := prior.creation
	creation: ^Held_Metadata_Pin
	policy := Held_Metadata_Policy.Absence_Only
	if prior.creation != {} {
		creation = &creation_pin
		policy = .Creation_Pin
	}
	value := prior.ticket
	if !node.directory do value = {prior.file.ticket.length, prior.file.ticket.digest}
	if changing && b.step == .App_Staple do value = {}
	ticket, ticket_check := tool_ticket_check(held, b, slot, after, value)
	// Until a new allowed ticket is measured, all preflight observations must
	// carry the complete retained metadata and content pins.
	if ticket_check.mode == .Measure && !changing do return tool_failure(.Pin)
	scratch: ^Held_Metadata_Scratch
	if ticket.mode == .Required {
		allocated: mem.Allocator_Error
		scratch, allocated = new(Held_Metadata_Scratch, held.allocator)
		if allocated != .None do return tool_failure(.Allocation)
	}
	result := tool_operand_read_metadata(node, parent, slot, prior, scope, policy, creation, ticket, ticket_check, scratch, changing, held.allocator)
	if scratch != nil && mem.free_with_size(scratch, size_of(Held_Metadata_Scratch), held.allocator) != .None && result.cleanup == .None {
		return tool_failure(result.primary, .IO)
	}
	return result
}

@(private)
tool_operand_read_metadata :: proc(node, parent: ^Tool_Operand_Node, slot: Tool_Operand_Slot, prior: Tool_Operand_Pin,
	scope: Held_Metadata_Scope, policy: Held_Metadata_Policy, creation: ^Held_Metadata_Pin, ticket: Held_Metadata_Ticket,
	ticket_check: Held_Metadata_Ticket_Check, scratch: ^Held_Metadata_Scratch, changing: bool, allocator: mem.Allocator,
) -> Engine_Outcome {
	if node.directory {
		metadata, failure := held_metadata_reobserve(node.fd, scope, ticket, scratch)
		if failure != {} do return tool_failure(failure.primary, failure.cleanup)
		e := held_metadata_compare(&metadata, scope, node.pin.stat.id, policy, creation, ticket, ticket_check)
		if e != .None do return tool_failure(e)
		node.pin.ticket = metadata.value
		return engine_ok()
	}
	if !changing && prior.file == {} do return tool_failure(.Pin)
	req := Held_File_Request{
		parent_id = parent.pin.stat.id, leaf = node.leaf, mode = node.mode, uid = posix.geteuid(),
		max_length = tool_operand_limit(slot), metadata_scope = scope, metadata_policy = policy,
		creation_pin = creation, ticket = ticket, ticket_check = ticket_check, ticket_scratch = scratch,
		retain = changing && (slot == .CLI || slot == .Main || slot == .Storage),
	}
	if !changing do req.expected = prior.file
	detail: Held_File_Failure
	observation: Held_File_Observation
	status: Held_File_Error
	if ticket.mode == .Required {
		observation, status = observe_held_file_with_ticket(parent.fd, node.fd, req, ticket.name, allocator, &detail)
	} else {
		observation, status = observe_held_file(parent.fd, node.fd, req, allocator, &detail)
	}
	if status != .None do return tool_file_failure(status, detail)
	node.pin.file = observation.pin
	primary := dd.Error.None
	if req.retain && !local.release_valid_image(observation.bytes) do primary = .Image
	if slot == .Entitlements && (observation.pin.content.length != len(EMPTY_ENTITLEMENTS) ||
		observation.pin.content.digest != dd.digest_bytes(transmute([]u8)string(EMPTY_ENTITLEMENTS))) {
		primary = .Pin
	}
	if observation.pin.stamp != node.pin.stat do primary = .Identity
	return tool_failure(primary, .IO if destroy_held_file(&observation) != .None else .None)
}

@(private)
tool_operand_root :: proc(held: ^Tool_Held_Operands, fd: posix.FD, pin: Tool_Operand_Pin,
	creation_scope: Held_Metadata_Scope,
) -> Engine_Outcome {
	root := &held.nodes[.Parent]
	root.fd = tool_dup(fd)
	if root.fd < 0 do return tool_failure(.IO)
	root.open = true
	root.pin = pin
	stamp, status := held_file_stat(root.fd)
	if status != .None do return tool_file_failure(status)
	if stamp != pin.stat || !tool_private_mode(root, stamp, stamp.id.device) do return tool_failure(.Identity)
	path_bytes: [MAX_TOOL_PATH+1]u8
	if tool_fd_path(root.fd, &path_bytes) != root.path do return tool_failure(.Identity)
	route := &held.release_route
	slash := tool_open_at(-1, "/", true)
	if slash < 0 do return tool_failure(.IO)
	route.fd[0], route.count = slash, 1
	route.pin.path = root.path
	route.stamp[0], status = held_file_stat(slash)
	if status != .None do return tool_file_failure(status)
	for i in 1 ..= strings.count(root.path, "/") {
		path := root.path[:tool_component_end(root.path, i)]
		leaf := path[strings.last_index_byte(path, '/')+1:]
		bytes: [256]u8
		name := tool_c_name(leaf, &bytes)
		if name == nil do return tool_failure(.Bounds)
		next := tool_open_at(route.fd[i-1], name, true)
		if next < 0 do return tool_failure(.Identity)
		route.fd[i], route.count = next, i+1
		route.stamp[i], status = held_file_stat(next)
		if status != .None do return tool_file_failure(status)
	}
	if route.stamp[route.count-1] != stamp do return tool_failure(.Identity)
	if (creation_scope == {}) != (pin.creation == {}) do return tool_failure(.Pin)
	if creation_scope != {} {
		container := route.stamp[route.count-2].id
		if creation_scope.root != container || creation_scope.parent != container ||
		   creation_scope.slot != root.leaf || creation_scope.kind != .Directory {
			return tool_failure(.Pin)
		}
		held.parent_creation_scope = creation_scope
		held.parent_creation_scope.slot = root.leaf
	}
	return tool_operand_root_edges(held)
}

@(private)
tool_operand_root_edges :: proc(held: ^Tool_Held_Operands) -> Engine_Outcome {
	route := &held.release_route
	for i in 1 ..< route.count {
		path := route.pin.path[:tool_component_end(route.pin.path, i)]
		leaf := path[strings.last_index_byte(path, '/')+1:]
		stamp, status := held_file_stat(route.fd[i])
		// Ancestors outside the private release parent can change unrelated
		// entries. Keep the exact named identity and protected lease instead.
		old := route.stamp[i]
		if status != .None || stamp.id != old.id || stamp.created != old.created ||
		   stamp.generation != old.generation || stamp.mode != old.mode || stamp.uid != old.uid ||
		   stamp.gid != old.gid || stamp.flags != old.flags {
		   return tool_failure(.Identity)
		  }
		if o := tool_check_route_edge(route.fd[i-1], route.fd[i], leaf, path, route.stamp[i-1], stamp); engine_bad(o) {
			return o
		}
	}
	return tool_no_acl(held.nodes[.Parent].fd)
}

@(private)
tool_operand_edges :: proc(held: ^Tool_Held_Operands, present: [Tool_Operand_Slot]bool, overmounted: bool) -> Engine_Outcome {
	if o := tool_operand_root_edges(held); engine_bad(o) do return o
	for node, slot in held.nodes {
		if !present[slot] {
			if slot != .Parent && held.nodes[node.parent].open {
				_, result := tool_operand_named(held.nodes[node.parent].fd, node.leaf)
				if result != .Membership do return tool_failure(.Membership if result == .None else result)
			}
			continue
		}
		if !node.open do return tool_failure(.Identity)
		current, status := held_file_stat(node.fd)
		if status != .None || current != node.pin.stat do return tool_failure(.Stale)
		if slot != .Parent && !(overmounted && slot == .Mount) {
			parent := &held.nodes[node.parent]
			if o := tool_check_edge(parent.fd, node.fd, node.leaf, node.path, current); engine_bad(o) do return o
		}
		if node.directory {
			if o := tool_operand_listing(held, slot); engine_bad(o) do return o
		}
		for earlier in 0 ..< int(slot) {
			prior := &held.nodes[Tool_Operand_Slot(earlier)]
			if prior.open && prior.pin.stat.id == current.id do return tool_failure(.Identity)
		}
	}
	return engine_ok()
}

@(private)
tool_clone_attachment :: proc(a: ^Attachment, allocator: mem.Allocator) -> bool {
	return tool_clone(&a.image.path, allocator) && tool_clone(&a.mountpoint, allocator) &&
		tool_clone(&a.device, allocator) && tool_clone(&a.volume_device, allocator)
}

@(private)
tool_operand_host_matches :: proc(p: ^Tool_Preparation, f: Tool_Host_Facts, post: bool) -> bool {
	h := &p.operands
	if f.keychain != h.keychain && (p.intent.action == .Sign || p.intent.action == .Submit) do return false
	if p.intent.action == .Submit && p.intent.target == .DMG && f.prior_app != h.prior_app do return false
	if p.intent.action == .Attach && post {
		return attachment_for(f.attachment, p.authority) && mount_current(f.attachment, f.mount) &&
			f.attachment.invocation == p.expected.id && f.attachment.image == p.facts.subject &&
			f.attachment.mountpoint == p.paths.mountpoint && f.attachment.mountpoint_id == p.facts.mountpoint_id
	}
	if p.intent.action == .Detach && post {
		return f.attachment == {} && f.mount == {} &&
			f.detach.attachment == h.attachment && f.detach.mountpoint_id == h.attachment.mountpoint_id &&
			f.detach.unmounted && f.detach.device_detached
	}
	return f.attachment == h.attachment && f.mount == h.mount &&
		(p.intent.action != .Detach || f.verified_mount == h.verified)
}

@(private)
tool_operand_app_frozen :: proc(h: ^Tool_Held_Operands, b: Engine_Boundary, after: bool) -> Engine_Outcome {
	pins := Held_Tree_Pins{
		root = h.nodes[.Set].fd, root_id = h.nodes[.Set].pin.stat.id,
		enclosing = "SOURCE", run = b.grant.run, attempt = b.grant.attempt, request = b.grant.request,
		enclosing_pin = h.nodes[.Source].pin.creation,
	}
	for &pin, s in pins.members {
		node := &h.nodes[Tool_Operand_Slot(int(Tool_Operand_Slot.App)+int(s))]
		if !node.open do continue
		pin.policy = .Creation_Pin if node.pin.creation != {} else .Absence_Only
		pin.identity = {node.pin.stat.id, node.pin.stat.generation, node.pin.stat.created}
		pin.creation = node.pin.creation
		pin.content = {node.pin.file.content.length, node.pin.file.content.digest}
		ticket := node.pin.ticket if node.directory else Held_Metadata_Ticket_Value{node.pin.file.ticket.length, node.pin.file.ticket.digest}
		if ticket != {} do pins.ticket = {.Pinned, ticket}
	}
	phase := Held_Tree_Phase.Final if tool_has_app_ticket(b, after) else .Pre_Ticket
	tree, failure := observe_native_held_app_tree(h.nodes[.Source].fd, h.nodes[.Source].pin.stat.id,
		h.nodes[.App].pin.stat.id, &h.stage, h.layout, phase, &pins, h.allocator)
	observed := tree.final_digest
	held_tree_destroy(&tree)
	if failure != {} do return tool_failure(failure.primary, failure.cleanup)
	if phase == .Final && (b.step >= .Create_Dmg || h.frozen != {}) && observed != h.frozen do return tool_failure(.Pin)
	return engine_ok()
}

@(private)
tool_operand_named_pin :: proc(node: ^Tool_Operand_Node) -> Named_Pin {
	return {node.path, node.pin.file.id, node.pin.file.content.digest}
}

@(private)
tool_operands_prepare :: proc(p: ^Tool_Preparation, input: Tool_Preparation_Input,
	request: Engine_Tool_Request, host: Tool_Host_Facts,
) -> (Tool_Preflight, Engine_Outcome) {
	h := &p.operands
	b, pins := p.boundary, input.operands
	a := mem.arena_allocator(&p.arena)
	h.allocator = input.engine.allocator
	h.stage = input.engine.stage^
	if !tool_clone(&h.stage.version, a) do return {}, tool_failure(.Allocation)
	for &member in h.stage.members {
		if !tool_clone(&member.name, a) do return {}, tool_failure(.Allocation)
	}
	h.layout = input.engine.authority.policy.app_layout
	if !tool_clone(&h.layout.attribute_name, a) || !tool_clone(&h.layout.attribute_path, a) do return {}, tool_failure(.Allocation)
	h.frozen, h.mount_app, h.mount_pins = pins.frozen_app, pins.mounted_app, pins.mounted_pins
	if (p.intent.action == .Create_Image || p.intent.action == .Attach || p.intent.action == .Detach ||
	    p.intent.mounted) && h.frozen == {} {
		return {}, tool_failure(.Pin)
	}
	h.prior_app = host.prior_app
	if request.attachment != host.attachment || request.verified_mount != host.verified_mount do return {}, tool_failure(.Identity)
	mounted := p.intent.mounted || p.intent.action == .Detach
	if mounted {
		if !attachment_for(host.attachment, p.authority) || !mount_current(host.attachment, host.mount) ||
		   (p.intent.action == .Detach && (host.verified_mount.attachment != host.attachment ||
		    host.verified_mount.inventory == {} || host.verified_mount.inventory != h.frozen)) {
			return {}, tool_failure(.Identity)
		}
		h.attachment = host.attachment
		if !tool_clone_attachment(&h.attachment, a) do return {}, tool_failure(.Allocation)
		h.mount = host.mount
		h.mount.image.path, h.mount.mountpoint = h.attachment.image.path, h.attachment.mountpoint
		h.mount.device, h.mount.volume_device = h.attachment.device, h.attachment.volume_device
		if p.intent.action == .Detach do h.verified = {h.attachment, h.frozen}
	} else if host.attachment != {} || host.mount != {} {
		return {}, tool_failure(.Identity)
	}
	if p.intent.action == .Sign || p.intent.action == .Submit {
		h.keychain = host.keychain
		h.keychain.binding = p.policy.signing
	}
	path_bytes: [MAX_TOOL_PATH+1]u8
	parent := tool_fd_path(input.release_parent, &path_bytes)
	if !root_pin_valid(b.grant.parent) || pins.nodes[.Parent].stat.id != b.grant.parent do return {}, tool_failure(.Identity)
	if e := tool_operand_paths(h, b.grant, parent, input.engine.asset, a); e != .None do return {}, tool_failure(e)
	nodes := &h.nodes
	p.paths = {nodes[.Source].path, nodes[.App].path, nodes[.ZIP].path, nodes[.DMG].path,
		nodes[.Entitlements].path, nodes[.Mount].path}
	if b.grant.operation != .Produce {
		p.paths.source, p.paths.app, p.paths.zip, p.paths.entitlements = "", "", "", ""
	}
	base := input.engine.paths
	if b.grant.operation != .Produce {
		if base.source != "" && base.source != nodes[.Source].path do return {}, tool_failure(.Identity)
		if base.app != "" && base.app != nodes[.App].path do return {}, tool_failure(.Identity)
		if base.zip != "" && base.zip != nodes[.ZIP].path do return {}, tool_failure(.Identity)
		if base.entitlements != "" && base.entitlements != nodes[.Entitlements].path do return {}, tool_failure(.Identity)
		p.paths = {base.source, base.app, base.zip, nodes[.DMG].path, base.entitlements, nodes[.Mount].path}
	}
	if base != p.paths do return {}, tool_failure(.Identity)
	if p.intent.mounted {
		app: Tool_Operand_Node
		if e := tool_operand_path(&app, {p.paths.mountpoint, "/", dd.BUNDLE_NAME}, a); e != .None do return {}, tool_failure(e)
		p.paths.app = app.path
	}
	if p.paths != request.paths do return {}, tool_failure(.Identity)
	if mounted && (h.attachment.mountpoint != p.paths.mountpoint || h.attachment.image.path != p.paths.dmg ||
	   h.attachment.mountpoint_id != pins.nodes[.Mount].stat.id || pins.underlying_mount < 0 ||
	   h.mount_pins.root.st_ino == 0 || !root_pin_valid(h.mount_app)) {
	   return {}, tool_failure(.Identity)
	  }
	rows, allocated := make([]Tool_Operand_Sibling, len(pins.siblings), a)
	if allocated != .None do return {}, tool_failure(.Allocation)
	h.siblings = rows
	for row, index in pins.siblings {
		if !engine_leaf(row.leaf) || !root_pin_valid(row.stat.id) || row.leaf == nodes[.Set].leaf ||
		   row.leaf == nodes[.Work].leaf || row.leaf == b.grant.destination.leaf {
		   return {}, tool_failure(.Membership)
		  }
		for prior in rows[:index] {
			if prior.leaf == row.leaf || prior.stat.id == row.stat.id do return {}, tool_failure(.Identity)
		}
		rows[index] = row
		if !tool_clone(&rows[index].leaf, a) do return {}, tool_failure(.Allocation)
	}
	if o := tool_operand_root(h, input.release_parent, pins.nodes[.Parent], pins.parent_creation_scope); engine_bad(o) {
		return {}, o
	}
	if o := tool_operand_read(h, b, .Parent, pins.nodes[.Parent], false, false); engine_bad(o) do return {}, o
	present := tool_operands_present(b, h.layout, false)
	for &node, slot in nodes {
		if slot == .Parent do continue
		want := pins.nodes[slot]
		if !present[slot] && want != {} do return {}, tool_failure(.Pin)
		if !nodes[node.parent].open {
			if present[slot] do return {}, tool_failure(.Membership)
			continue
		}
		covered := pins.underlying_mount if mounted && slot == .Mount else posix.FD(-1)
		if o := tool_operand_open(h, slot, present[slot], covered); engine_bad(o) do return {}, o
		if !present[slot] do continue
		if node.pin.stat != want.stat do return {}, tool_failure(.Stale)
		// The private source and its original stage slots must carry the
		// retained creation stamps. Unwitnessed tool outputs use absence.
		if ((slot == .Storage && b.step <= .Sign_Storage) || (slot == .CLI && b.step <= .Sign_Cli) ||
		    (slot == .Main && b.step <= .Sign_Main) || slot == .Source || slot == .Set ||
		    slot == .Checksum || slot == .Manifest || (slot == .DMG && b.grant.operation == .Handoff) ||
		    slot == .Work || slot == .Mount || slot == .Entitlements ||
		    (slot >= .App && slot <= .Icon && slot != .Ticket &&
		     slot != .Storage && slot != .CLI && slot != .Main)) && want.creation == {} {
			return {}, tool_failure(.Pin)
		}
		node.pin = want
		if o := tool_operand_read(h, b, slot, want, false, false); engine_bad(o) do return {}, o
		if node.pin != want do return {}, tool_failure(.Stale)
		if !tool_operand_stage_pin(h, b, slot) do return {}, tool_failure(.Pin)
	}
	if o := tool_operand_edges(h, present, mounted); engine_bad(o) do return {}, o
	if present[.Signature] {
		if o := tool_operand_app_frozen(h, b, false); engine_bad(o) do return {}, o
	}
	if mounted {
		if h.attachment.image != tool_operand_named_pin(&nodes[.DMG]) do return {}, tool_failure(.Pin)
		if o := tool_operand_mounted(p, h, host, false, p.intent.mounted); engine_bad(o) do return {}, o
	}
	pre := Tool_Preflight{
		keychain = h.keychain, prior_app = h.prior_app, attachment = h.attachment, verified_mount = h.verified,
		current_mount = h.mount,
	}
	#partial switch p.intent.action {
	case .Zip, .Create_Image:
		pre.output_absent = true
		pre.source_only_noko_app = p.intent.action == .Create_Image
	case .Sign:
		if p.intent.target == .App do pre.entitlements = tool_operand_named_pin(&nodes[.Entitlements])
	case .Submit:
		pre.subject = tool_operand_named_pin(&nodes[.ZIP if p.intent.target == .App else .DMG])
	case .Attach:
		pre.subject = tool_operand_named_pin(&nodes[.DMG])
		pre.mountpoint_id, pre.mountpoint_fresh = nodes[.Mount].pin.stat.id, true
	}
	if pre.subject != request.subject do return {}, tool_failure(.Pin)
	return pre, engine_ok()
}

// Replacement evidence comes from the existing exclusive custody owner.
// An inode observed only after launch cannot itself supply this fact.
Tool_Replacement_Pins :: [Tool_Operand_Slot]dd.Root_ID

@(private)
tool_operand_delta :: proc(old, new: Held_File_Stamp, allow_time, allow_length, allow_links: bool) -> bool {
	wanted := old
	if allow_time do wanted.changed, wanted.modified = new.changed, new.modified
	if allow_length do wanted.length = new.length
	if allow_links do wanted.links = new.links
	return wanted == new
}

@(private)
tool_parent_delta :: proc(before, after: ^Tool_Held_Operands, slot: Tool_Operand_Slot) -> bool {
	old, new := before.nodes[slot].pin.stat, after.nodes[slot].pin.stat
	entries, directories: u64
	created: ^Tool_Operand_Node
	replaced := false
	for &child, index in after.nodes {
		if index == .Parent || child.parent != slot do continue
		prior := &before.nodes[index]
		if prior.open {
			entries += 1
			if prior.directory do directories += 1
			if child.pin.stat.id != prior.pin.stat.id do replaced = true
		} else if child.open {
			if created != nil do return false // One addition per parent in the reviewed matrix.
			created = &child
		}
	}
	if created == nil do return tool_operand_delta(old, new, replaced, replaced, false)
	kind := Held_Metadata_Kind.Directory if created.directory else .File
	return held_metadata_parent_links(u64(old.links), u64(new.links), entries, directories, kind) &&
		tool_operand_delta(old, new, true, true, true)
}

@(private)
tool_operand_post_open :: proc(p: ^Tool_Preparation, observed: ^Tool_Held_Operands,
	present: [Tool_Operand_Slot]bool, f: Tool_Host_Facts, new_fds: ^[Tool_Operand_Slot]bool,
) -> Engine_Outcome {
	before := &p.operands
	mounted := p.intent.mounted || p.intent.action == .Attach
	for &node, slot in observed.nodes {
		old := &before.nodes[slot]
		if !present[slot] || slot == .Parent do continue
		mutable := tool_mutable_operand(p.intent, slot, before.layout)
		named := old.pin.stat
		if !(mounted && slot == .Mount) {
			var_result: dd.Error
			named, var_result = tool_operand_named(observed.nodes[node.parent].fd, node.leaf)
			if var_result != .None do return tool_failure(var_result)
		}
		if old.open && named.id == old.pin.stat.id {
			if f.replacements[slot] != {} do return tool_failure(.Identity)
			node.pin.stat = named
			if mutable && !node.directory {
				attribute := p.intent.action == .Staple && p.intent.target == .App && before.layout.ticket == .Attribute
				if !tool_operand_delta(old.pin.stat, named, true, !attribute, false) ||
				   (attribute && old.pin.stat.modified != named.modified) {
				   return tool_failure(.Stale)
				  }
			}
			continue
		}
		if !mutable do return tool_failure(.Stale)
		if old.open {
			if node.directory || (p.intent.action == .Staple && p.intent.target == .App) ||
			   named.id != f.replacements[slot] || named.id == {} {
			   return tool_failure(.Identity)
			  }
			still_held, status := held_file_stat(old.fd)
			// Reject reuse or a move of the old inode to another name.
			if status != .None || still_held.links != 0 ||
			   !tool_operand_delta(old.pin.stat, still_held, true, false, true) ||
			   old.pin.stat.modified != still_held.modified {
			   return tool_failure(.Identity)
			  }
		} else if f.replacements[slot] != {} {
			return tool_failure(.Identity)
		}
		node.open, node.pin = false, {}
		o := tool_operand_open(observed, slot, true, -1)
		new_fds[slot] = node.open
		if engine_bad(o) do return o
		if node.pin.stat != named do return tool_failure(.Stale)
	}
	for &node, slot in observed.nodes {
		if !present[slot] || !node.directory || !before.nodes[slot].open do continue
		if !tool_parent_delta(before, observed, slot) {
			attribute := tool_mutable_operand(p.intent, slot, before.layout) && p.intent.action == .Staple
			if !attribute || !tool_operand_delta(before.nodes[slot].pin.stat, node.pin.stat, true, false, false) ||
			   before.nodes[slot].pin.stat.modified != node.pin.stat.modified {
			   return tool_failure(.Stale)
			  }
		}
	}
	return tool_operand_edges(observed, present, mounted)
}

@(private)
tool_operand_post_measure :: proc(p: ^Tool_Preparation, observed: ^Tool_Held_Operands,
	present: [Tool_Operand_Slot]bool, f: Tool_Host_Facts,
) -> Engine_Outcome {
	before, b := &p.operands, p.boundary
	sync: [Tool_Operand_Slot]bool
	for node, slot in observed.nodes {
		if !present[slot] || !tool_mutable_operand(p.intent, slot, before.layout) do continue
		sync[slot] = true
		if !before.nodes[slot].open || before.nodes[slot].pin.stat.id != node.pin.stat.id {
			sync[node.parent] = true
		}
	}
	for index := len(observed.nodes)-1; index >= 0; index -= 1 {
		slot := Tool_Operand_Slot(index)
		if sync[slot] {
			if e := tool_operand_sync(observed.nodes[slot].fd); e != .None do return tool_failure(e)
		}
	}
	for &node, slot in observed.nodes {
		if !present[slot] do continue
		old := &before.nodes[slot]
		prior := old.pin
		if prior.stat.id != node.pin.stat.id do prior = {}
		changing := tool_mutable_operand(p.intent, slot, before.layout)
		node.pin.creation = prior.creation
		if o := tool_operand_read(observed, b, slot, prior, true, changing); engine_bad(o) do return o
		if !changing && (node.pin.file != prior.file || node.pin.ticket != prior.ticket) do return tool_failure(.Stale)
		if changing && p.intent.action == .Staple && p.intent.target == .App && slot != .Ticket &&
		   node.pin.file.content != prior.file.content {
		   return tool_failure(.Stale)
		  }
		if changing && slot == .DMG {
			if node.pin.file.content.digest == old.pin.file.content.digest do return tool_failure(.Stale)
			if p.intent.action == .Staple && f.embedded_ticket != tool_operand_named_pin(&node) do return tool_failure(.Pin)
		}
		if changing {
			measured := node.pin
			if o := tool_operand_read(observed, b, slot, measured, true, false); engine_bad(o) do return o
			if node.pin != measured do return tool_failure(.Stale)
		}
	}
	if present[.Signature] {
		if o := tool_operand_app_frozen(observed, b, true); engine_bad(o) do return o
	}
	if p.intent.mounted || p.intent.action == .Attach {
		if o := tool_operand_mounted(p, observed, f, p.intent.action == .Attach); engine_bad(o) do return o
	}
	return tool_operand_edges(observed, present, p.intent.mounted || p.intent.action == .Attach)
}

@(private)
tool_operands_recheck :: proc(p: ^Tool_Preparation, f: Tool_Host_Facts, post: bool) -> Engine_Outcome {
	h, b := &p.operands, p.boundary
	present := tool_operands_present(b, h.layout, post)
	if !post {
		mounted := p.intent.mounted || p.intent.action == .Detach
		if o := tool_operand_edges(h, present, mounted); engine_bad(o) do return o
		for node, slot in h.nodes {
			if !present[slot] do continue
			if o := tool_operand_read(h, b, slot, node.pin, false, false); engine_bad(o) do return o
		}
		if present[.Signature] {
			if o := tool_operand_app_frozen(h, b, false); engine_bad(o) do return o
		}
		if mounted {
			if o := tool_operand_mounted(p, h, f, false); engine_bad(o) do return o
		}
		return tool_operand_edges(h, present, mounted)
	}

	// Borrow original descriptors in this view. Only newly opened result
	// descriptors are owned here; keep originals live through comparison.
	after := Tool_Held_Operands{
		nodes = h.nodes, siblings = h.siblings, layout = h.layout, stage = h.stage,
		frozen = h.frozen, allocator = h.allocator, mount_pins = h.mount_pins,
		mount_app = h.mount_app, release_route = h.release_route,
		parent_creation_scope = h.parent_creation_scope,
	}
	new_fds: [Tool_Operand_Slot]bool
	result := tool_operand_post_open(p, &after, present, f, &new_fds)
	if !engine_bad(result) do result = tool_operand_post_measure(p, &after, present, f)
	for index := len(after.nodes)-1; index >= 0; index -= 1 {
		slot := Tool_Operand_Slot(index)
		if new_fds[slot] && posix.close(after.nodes[slot].fd) != .OK && result.cleanup == .None {
			result = tool_failure(result.primary, .IO)
		}
	}
	if !engine_bad(result) {
		for node, slot in after.nodes do p.after[slot] = node.pin
	}
	return result
}

// Value-only revision observations. A successful postflight and a separate
// owner reinspection are required before adopting a revision as the next pin.
native_tool_operand_pins :: proc(p: ^Tool_Preparation, post: bool) -> [Tool_Operand_Slot]Tool_Operand_Pin {
	if p == nil || !p.active || p.expected.id == {} do return {}
	if post do return p.after
	pins: [Tool_Operand_Slot]Tool_Operand_Pin
	for node, slot in p.operands.nodes do pins[slot] = node.pin
	return pins
}

@(private)
tool_operand_stage_pin :: proc(h: ^Tool_Held_Operands, b: Engine_Boundary, slot: Tool_Operand_Slot) -> bool {
	stage_bytes := slot == .Plist || slot == .Icon || (slot == .Storage && b.step <= .Sign_Storage) ||
		(slot == .CLI && b.step <= .Sign_Cli) || (slot == .Main && b.step <= .Sign_Main)
	if !stage_bytes do return true
	spec := held_tree_spec(Held_Tree_Slot(int(slot)-int(Tool_Operand_Slot.App)))
	for m in h.stage.members {
		if m.name == spec.path do return h.nodes[slot].pin.file.content == (Held_File_Content{m.length, m.digest})
	}
	return false
}
