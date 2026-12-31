#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

Source_Copy_Purpose :: enum { Forward, Containment }

Source_Copy_Custody :: struct {
	data: rawptr,
	// lifetime: data and its exclusive lease outlive the owner. Current checks
	// the exact consumed grant, named roots and source custody synchronously.
	// Containment checks permission to remove the owned subset after a stop.
	// Neither invocation can modify the tree, close descriptors or dispatch work.
	current: proc(rawptr, Engine_Boundary, Source_Copy_Purpose) -> Engine_Outcome,
}

Source_Copy_Request :: struct {
	boundary: Engine_Boundary,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	stage: ^dd.Bundle,
	revision: string,
	layout: image.Inventory_Layout,
	allocator: mem.Allocator,
}

@(private)
Source_Copy_Slot :: enum { Candidate, Source, App, Contents, Plist, MacOS, CLI, Main, Storage, Resources, Icon }

@(private)
SOURCE_COPY_TREE :: [Source_Copy_Slot]Held_Tree_Slot{
	.Candidate = .App, .Source = .App,
	.App = .App, .Contents = .Contents, .Plist = .Plist, .MacOS = .MacOS, .CLI = .CLI,
	.Main = .Main, .Storage = .Storage, .Resources = .Resources, .Icon = .Icon,
}

@(private)
SOURCE_COPY_PARENT :: [Source_Copy_Slot]Source_Copy_Slot{
	.Candidate = .Candidate, .Source = .Candidate, .App = .Source, .Contents = .App,
	.Plist = .Contents, .MacOS = .Contents, .CLI = .MacOS, .Main = .MacOS, .Storage = .MacOS,
	.Resources = .Contents, .Icon = .Resources,
}

@(private)
SOURCE_COPY_PATH :: [Source_Copy_Slot]string{
	.Candidate = "",
	.Source = "SOURCE", .App = "SOURCE/" + dd.BUNDLE_NAME,
	.Contents = "SOURCE/" + dd.BUNDLE_NAME + "/Contents",
	.Plist = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/Info.plist",
	.MacOS = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/MacOS",
	.CLI = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/MacOS/noko",
	.Main = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/MacOS/noko-app",
	.Storage = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/MacOS/noko-storage",
	.Resources = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/Resources",
	.Icon = "SOURCE/" + dd.BUNDLE_NAME + "/Contents/Resources/NokoAppIcon.icns",
}

@(private)
SOURCE_COPY_WRITE_CHUNK :: 128 * 1024

// In-memory comparisons can sample less often than filesystem mutations.
@(private)
SOURCE_COPY_COMPARE_CHUNK :: 1024 * 1024

@(private)
Source_Copy_Node :: struct {
	fd: posix.FD,
	open, owned: bool,
	creation: Held_Metadata_Pin,
	stat: posix.stat_t,
}

// Initialize to zero at a fixed address. Never copy or reset after start.
// The release parent and custody are borrowed. The fixed inventory owns each
// captured fd and each first file observation until contain or close.
Source_Copy_Owner :: struct {
	_self: ^Source_Copy_Owner,
	_parent: posix.FD,
	_parent_stat: posix.stat_t,
	_boundary: Engine_Boundary,
	_custody: Source_Copy_Custody,
	_candidate: [len("candidate-") + 2 * size_of(dd.ID) + 1]u8,
	_nodes: [Source_Copy_Slot]Source_Copy_Node,
	_tree: Held_Tree_Pins,
	_files: [Source_Copy_Slot]Held_File_Observation,
	_ticket_slot: Held_Tree_Slot,
	_ticket_name: [image.MAX_TICKET_ATTRIBUTE_NAME]u8,
	_ticket_length: int,
	_unpinned, _ready, _closed: bool,
	_uncertain_slot: Source_Copy_Slot,
	_close_outcome, _contain_outcome: Engine_Outcome,
}

@(private)
source_copy_parent_slot :: proc(slot: Source_Copy_Slot) -> Source_Copy_Slot {
	parents := SOURCE_COPY_PARENT
	return parents[slot]
}

@(private)
source_copy_tree_slot :: proc(slot: Source_Copy_Slot) -> Held_Tree_Slot {
	slots := SOURCE_COPY_TREE
	return slots[slot]
}

@(private)
source_copy_leaf :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> cstring {
	#partial switch slot {
	case .Candidate: return cstring(raw_data(o._candidate[:]))
	case .Source: return "SOURCE"
	case: return held_tree_spec(source_copy_tree_slot(slot)).leaf
	}
}

@(private)
source_copy_parent_fd :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> posix.FD {
	return o._parent if slot == .Candidate else o._nodes[source_copy_parent_slot(slot)].fd
}

@(private)
source_copy_kind :: proc(slot: Source_Copy_Slot) -> Held_Metadata_Kind {
	return .Directory if slot < .App || held_tree_spec(source_copy_tree_slot(slot)).kind == .Directory else .File
}

@(private)
source_copy_scope :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Held_Metadata_Scope {
	g := o._boundary.grant
	root := g.parent if slot == .Candidate else o._tree.root_id
	parent := g.parent if slot == .Candidate else o._nodes[source_copy_parent_slot(slot)].creation.identity.id
	paths := SOURCE_COPY_PATH
	path := string(source_copy_leaf(o, slot)) if slot == .Candidate else paths[slot]
	return {g.run, g.attempt, g.request, root, parent, path, source_copy_kind(slot)}
}

@(private)
source_copy_ticket :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot, scope: Held_Metadata_Scope) -> Held_Metadata_Ticket {
	if slot >= .App && o._ticket_length != 0 && source_copy_tree_slot(slot) == o._ticket_slot {
		return {.Forbidden, scope.slot, string(o._ticket_name[:o._ticket_length])}
	}
	return {mode = .No_Ticket}
}

@(private)
source_copy_error :: proc(primary: dd.Error, cleanup: dd.Error = .None, unknown := false) -> Engine_Outcome {
	status := Engine_Status.Refused
	if primary == .IO || primary == .Allocation do status = .Failed
	if unknown || cleanup != .None || primary == .Recovery_Required do status = .Unknown
	if primary == .None && status != .Unknown do return engine_ok()
	return engine_normalize({status, primary, cleanup})
}

@(private)
source_copy_current :: proc(o: ^Source_Copy_Owner, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	return engine_normalize(o._custody.current(o._custody.data, o._boundary, purpose))
}

@(private)
source_copy_set_layout :: proc(o: ^Source_Copy_Owner, layout: image.Inventory_Layout) -> dd.Error {
	walk: Held_Tree_Walk
	if err := held_tree_layout(&walk, layout); err != .None do return err
	if layout.ticket == .Attribute {
		if len(layout.attribute_name) > len(o._ticket_name) || strings.index_byte(layout.attribute_name, 0) >= 0 {
			return .Pin
		}
		o._ticket_slot = walk.attribute_slot
		o._ticket_length = copy(o._ticket_name[:], layout.attribute_name)
	}
	return .None
}

@(private)
source_copy_source_valid :: proc(o: ^Source_Copy_Owner, r: Source_Copy_Request, source: ^local.Release_Source) -> Engine_Outcome {
	if source == nil || r.stage == nil || source.description != r.stage^ ||
	   r.build.generation == {} || r.build.digest == {} || r.bundle.generation == {} || r.bundle.digest == {} ||
	   source.build != r.build || source.bundle != r.bundle || r.stage.build_digest != r.build.digest ||
	   r.stage.tree_digest == {} || source.target != local.RELEASE_SOURCE_TARGET ||
	   len(r.revision) != len(source.revision) || string(source.revision[:]) != r.revision {
		return engine_refuse(.Pin)
	}
	for slot in Source_Copy_Slot {
		if slot <= .App do continue
		i := int(slot) - int(Source_Copy_Slot.App) - 1
		m, bytes := r.stage.members[i], source.files[i]
		spec := held_tree_spec(source_copy_tree_slot(slot))
		kind: dd.Member_Kind
		switch spec.kind {
		case .Directory: kind = .Directory
		case .Plist: kind = .Plist
		case .Icon: kind = .Icon
		case .Executable: kind = .Executable
		case .Invalid, .Seal, .Ticket: return engine_refuse(.Membership)
		}
		if m.name != spec.path || m.kind != kind || m.role != spec.role || m.mode != spec.mode {
			return engine_refuse(.Membership)
		}
		if m.kind == .Directory {
			if bytes != nil || m.length != 0 || m.digest != {} do return engine_refuse(.Membership)
			continue
		}
		if m.length == 0 || m.length > held_tree_limit(spec.kind) || u64(len(bytes)) != m.length {
			return engine_refuse(.Bounds)
		}
		if m.digest == {} do return engine_refuse(.Pin)
		h: sha2.Context_256
		sha2.init_256(&h)
		for offset := 0; offset < len(bytes); {
			if now := source_copy_current(o, .Forward); engine_bad(now) do return now
			end := offset + min(SOURCE_COPY_COMPARE_CHUNK, len(bytes) - offset)
			sha2.update(&h, bytes[offset:end])
			offset = end
		}
		digest: dd.Digest
		sha2.final(&h, digest[:])
		if digest != m.digest do return engine_refuse(.Stale)
		if m.kind == .Executable && !local.release_valid_image(bytes) do return engine_refuse(.Image)
	}
	return engine_ok()
}

@(private)
Source_Copy_Capture :: struct {
	owner: ^Source_Copy_Owner,
	scope: Held_Metadata_Scope,
	outcome: Engine_Outcome,
}

@(private)
source_copy_capture_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	check := (^Source_Copy_Capture)(data)
	if check == nil || check.owner == nil || scope != check.scope do return .Authority
	// The capture helper checks the route itself while the new entry is
	// in flight. It publishes no pin if this current check fails.
	check.outcome = source_copy_current(check.owner, .Forward)
	return check.outcome.primary
}

@(private)
source_copy_capture :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Engine_Outcome {
	if before := source_copy_check(o, .Forward); engine_bad(before) do return before
	scope := source_copy_scope(o, slot)
	parent := source_copy_parent_fd(o, slot)
	root := o._parent if slot == .Candidate else o._tree.root
	check := Source_Copy_Capture{owner = o, scope = scope}
	// lifetime: check and its scope are borrowed synchronously by capture.
	fd, pin, failure := held_metadata_capture_create(root, parent, scope, {&check, source_copy_capture_current})
	if failure != {} {
		if failure.entry_may_exist do o._unpinned, o._uncertain_slot = true, slot
		if engine_bad(check.outcome) {
			out := check.outcome
			if out.cleanup == .None do out.cleanup = failure.cleanup
			if out.cleanup != .None || failure.entry_may_exist do out.status = .Unknown
			return out
		}
		return source_copy_error(failure.primary, failure.cleanup, failure.entry_may_exist)
	}

	node := &o._nodes[slot]
	node^ = {fd = fd, open = true, owned = true, creation = pin}
	#partial switch slot {
	case .Candidate: o._tree.root, o._tree.root_id = fd, pin.identity.id
	case .Source: o._tree.enclosing_pin = pin
	case: o._tree.members[source_copy_tree_slot(slot)] = {policy = .Creation_Pin, identity = pin.identity, creation = pin}
	}
	fresh: posix.stat_t
	if err := held_tree_fd_stat(fd, &fresh); err != .None do return source_copy_error(err, unknown = true)
	mode: u16 = 0o100600 if scope.kind == .File else 0o040700
	if held_tree_identity(fresh) != pin.identity || fresh.st_uid != posix.geteuid() ||
	   fresh.st_flags != 0 || transmute(u16)fresh.st_mode != mode ||
	   (scope.kind == .File && (fresh.st_size != 0 || fresh.st_nlink != 1)) ||
	   (scope.kind == .Directory && fresh.st_nlink != 2) {
		return source_copy_error(.Identity, unknown = true)
	}
	if pin.identity.id == o._boundary.grant.parent do return source_copy_error(.Identity, unknown = true)
	for sibling in Source_Copy_Slot {
		if sibling != slot && o._nodes[sibling].owned && o._nodes[sibling].creation.identity.id == pin.identity.id {
			return source_copy_error(.Identity, unknown = true)
		}
	}
	node.stat = fresh
	if err := source_copy_parent_changed(o, slot, true); err != .None do return source_copy_error(err, unknown = true)
	return source_copy_check(o, .Forward)
}

@(private)
source_copy_write :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot, bytes: []u8) -> Engine_Outcome {
	node := &o._nodes[slot]
	for offset := 0; offset < len(bytes); {
		if before := source_copy_check(o, .Forward); engine_bad(before) do return before
		count := min(SOURCE_COPY_WRITE_CHUNK, len(bytes) - offset)
		n := posix.pwrite(node.fd, raw_data(bytes[offset:offset+count]), uint(count), posix.off_t(offset))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > count do return source_copy_error(.IO, unknown = n > count)
		offset += n

		after: posix.stat_t
		if err := held_tree_fd_stat(node.fd, &after); err != .None do return source_copy_error(err, unknown = true)
		before := node.stat
		before.st_size, before.st_mtim, before.st_ctim = posix.off_t(offset), after.st_mtim, after.st_ctim
		if !held_tree_stable(before, after) do return source_copy_error(.Identity, unknown = true)
		node.stat = after
		if checked := source_copy_check(o, .Forward); engine_bad(checked) do return checked
	}
	return engine_ok()
}

@(private)
source_copy_chmod :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Engine_Outcome {
	node := &o._nodes[slot]
	mode := held_tree_spec(source_copy_tree_slot(slot)).mode
	for {
		if checked := source_copy_check(o, .Forward); engine_bad(checked) do return checked
		if posix.fchmod(node.fd, transmute(posix.mode_t)mode) == .OK do break
		if posix.errno() != .EINTR do return source_copy_error(.IO)
	}
	after: posix.stat_t
	if err := held_tree_fd_stat(node.fd, &after); err != .None do return source_copy_error(err, unknown = true)
	expected := node.stat
	expected.st_mode = transmute(posix.mode_t)((transmute(u16)expected.st_mode & 0o170000) | mode)
	expected.st_ctim = after.st_ctim
	if !held_tree_stable(expected, after) do return source_copy_error(.Identity, unknown = true)
	node.stat = after
	return source_copy_check(o, .Forward)
}

@(private)
source_copy_sync :: proc(o: ^Source_Copy_Owner, fd: posix.FD, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	interrupted := false
	for {
		if before := source_copy_check(o, purpose); engine_bad(before) {
			if interrupted do before.status = .Unknown
			return before
		}
		if posix.fsync(fd) == .OK do return source_copy_check(o, purpose)
		if posix.errno() != .EINTR do return source_copy_error(.IO, unknown = true)
		interrupted = true
	}
}

@(private)
source_copy_file_error :: proc(err: Held_File_Error) -> dd.Error {
	switch err {
	case .None: return .None
	case .Identity, .Volume: return .Identity
	case .Metadata: return .Metadata
	case .Mismatch: return .Stale
	case .Bounds: return .Bounds
	case .IO, .Cleanup: return .IO
	case .Allocation: return .Allocation
	case .Invalid: return .Invalid
	}
	return .Invalid
}

// Shared with the independent walk. Once measured, a file must match its full
// first pin. Each request borrows its issuance path and original creation pin.
@(private)
source_copy_file_request :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Held_File_Request {
	tree_slot := source_copy_tree_slot(slot)
	spec, pin := held_tree_spec(tree_slot), o._tree.members[tree_slot]
	scope := source_copy_scope(o, slot)
	request := Held_File_Request{
		parent_id = scope.parent, leaf = string(spec.leaf), uid = posix.geteuid(),
		mode = spec.mode, max_length = held_tree_limit(spec.kind),
		expected = Held_File_Content{pin.content.length, pin.content.digest},
		metadata_scope = scope, metadata_policy = .Creation_Pin, creation_pin = &o._nodes[slot].creation,
		ticket = source_copy_ticket(o, slot, scope), retain = true,
	}
	if o._files[slot].pin.id != {} do request.expected = o._files[slot].pin
	return request
}

@(private)
source_copy_observe :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot, bytes: []u8, allocator: mem.Allocator) -> Engine_Outcome {
	if before := source_copy_check(o, .Forward); engine_bad(before) do return before
	failure: Held_File_Failure
	got, err := observe_held_file(source_copy_parent_fd(o, slot), o._nodes[slot].fd,
		source_copy_file_request(o, slot), allocator, &failure)
	if err != .None {
		if err == .Cleanup do return source_copy_error(source_copy_file_error(failure.primary), .IO)
		return source_copy_error(source_copy_file_error(err))
	}
	// Move the allocation into fixed owner storage before another check.
	o._files[slot] = got
	got = {}
	readback := o._files[slot].bytes
	if len(readback) != len(bytes) do return engine_refuse(.Stale)
	for offset := 0; offset < len(bytes); {
		if now := source_copy_current(o, .Forward); engine_bad(now) do return now
		end := offset + min(SOURCE_COPY_COMPARE_CHUNK, len(bytes) - offset)
		if string(readback[offset:end]) != string(bytes[offset:end]) do return engine_refuse(.Stale)
		offset = end
	}
	return source_copy_check(o, .Forward)
}

@(private)
source_copy_reopen :: proc(o: ^Source_Copy_Owner, slot: Source_Copy_Slot) -> Engine_Outcome {
	if before := source_copy_check(o, .Forward); engine_bad(before) do return before
	node := &o._nodes[slot]
	if err := source_copy_close_node(node); err != .None do return source_copy_error(err, err)
	leaf := source_copy_leaf(o, slot)
	parent := source_copy_parent_fd(o, slot)
	directory := source_copy_kind(slot) == .Directory
	opened: Held_Tree_Node
	err := held_tree_open_node(&opened, parent, leaf, directory, transmute(u16)node.stat.st_mode & 0o777,
		node.creation.identity.id, posix.geteuid(), held_tree_limit(held_tree_spec(source_copy_tree_slot(slot)).kind))
	if opened.open do node.fd, node.open = opened.fd, true
	if err != .None do return source_copy_error(err, unknown = true)
	if slot == .Candidate do o._tree.root = node.fd
	return source_copy_check(o, .Forward)
}

// Create only candidate-<attempt>/SOURCE/Noko.app. The request stage and exact
// second snapshot borrow for this call. The host already checked Tool_Paths,
// original-source continuity, the boundary and independent lease. This call
// consumes no grant and releases no Engine_Stage_Copy. Every return leaves the
// owner available for explicit containment or close, with no retry on it.
source_copy_create :: proc(o: ^Source_Copy_Owner, parent: posix.FD, r: Source_Copy_Request,
                           source: ^local.Release_Source, custody: Source_Copy_Custody) -> Engine_Outcome {
	if o == nil || o._self != nil do return engine_refuse(.Invalid)
	g := r.boundary.grant
	if parent < 0 || custody.current == nil || r.boundary.step != .Private_Copy || g.operation != .Produce ||
	   g.run == {} || g.attempt == {} || g.request == {} || !root_pin_valid(g.parent) {
		return engine_refuse(.Authority)
	}
	if r.allocator.procedure == nil do return engine_refuse(.Invalid)
	o._self, o._parent, o._boundary, o._custody = o, parent, r.boundary, custody
	o._tree = {root = -1, enclosing = "SOURCE", run = g.run, attempt = g.attempt, request = g.request}
	at := copy(o._candidate[:], "candidate-")
	hex := "0123456789abcdef"
	for b in g.attempt {
		o._candidate[at], o._candidate[at + 1] = hex[b >> 4], hex[b & 15]
		at += 2
	}
	if layout := source_copy_set_layout(o, r.layout); layout != .None do return engine_refuse(layout)
	if src := source_copy_source_valid(o, r, source); engine_bad(src) do return src
	if now := source_copy_current(o, .Forward); engine_bad(now) do return now
	if err := held_tree_fd_stat(parent, &o._parent_stat); err != .None do return source_copy_error(err)
	if held_tree_identity(o._parent_stat).id != g.parent || o._parent_stat.st_uid != posix.geteuid() ||
	   transmute(u16)o._parent_stat.st_mode != 0o040700 || o._parent_stat.st_flags != 0 {
		return engine_refuse(.Identity)
	}

	for slot in Source_Copy_Slot {
		if created := source_copy_capture(o, slot); engine_bad(created) do return created
		if source_copy_kind(slot) == .Directory do continue
		i := int(slot) - int(Source_Copy_Slot.App) - 1
		member := r.stage.members[i]
		o._tree.members[source_copy_tree_slot(slot)].content = {member.length, member.digest}
		if written := source_copy_write(o, slot, source.files[i]); engine_bad(written) do return written
		if changed := source_copy_chmod(o, slot); engine_bad(changed) do return changed
		if synced := source_copy_sync(o, o._nodes[slot].fd, .Forward); engine_bad(synced) do return synced
	}
	for i := len(o._nodes) - 1; i >= 0; i -= 1 {
		slot := Source_Copy_Slot(i)
		if source_copy_kind(slot) == .File do continue
		if slot >= .App {
			if changed := source_copy_chmod(o, slot); engine_bad(changed) do return changed
		}
		if synced := source_copy_sync(o, o._nodes[slot].fd, .Forward); engine_bad(synced) do return synced
	}
	if synced := source_copy_sync(o, o._parent, .Forward); engine_bad(synced) do return synced

	for slot in Source_Copy_Slot {
		if source_copy_kind(slot) == .File {
			i := int(slot) - int(Source_Copy_Slot.App) - 1
			if read := source_copy_observe(o, slot, source.files[i], r.allocator); engine_bad(read) do return read
		}
		if reopened := source_copy_reopen(o, slot); engine_bad(reopened) do return reopened
	}
	o._ready = true
	return engine_ok()
}
