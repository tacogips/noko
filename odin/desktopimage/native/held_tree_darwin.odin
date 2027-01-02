#+build darwin
package imagenative

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

Held_Tree_Phase :: enum u8 { Invalid, Pre_Ticket, Final }

Held_Tree_Failure :: struct {
	primary, cleanup: dd.Error,
}

Held_Tree_Content_Pin :: struct {
	length: u64,
	digest: dd.Digest,
}

Held_Tree_Node_Pin :: struct {
	policy: Held_Metadata_Policy,
	identity: Held_Metadata_Identity,
	creation: Held_Metadata_Pin,
	content: Held_Tree_Content_Pin,
}

// Fixed keys are the exact slots of HELD_TREE_LAYOUT. The unused ticket file
// slot is zero. The independent custody owner retains these entries and the
// file content pins for the current revision across observations. Only
// independently identified tool outputs can use Absence_Only.
Held_Tree_Pins :: struct {
	root: posix.FD,
	root_id: dd.Root_ID,
	enclosing: string,
	run, attempt: dd.ID,
	request: dd.Digest,
	enclosing_pin: Held_Metadata_Pin,
	members: [Held_Tree_Slot]Held_Tree_Node_Pin,
	ticket: Held_Metadata_Ticket_Check,
}

Held_Tree_Mount_Pins :: struct {
	run, attempt: dd.ID,
	request, frozen_digest: dd.Digest,
	root: posix.stat_t,
	members: [Held_Tree_Slot]posix.stat_t,
}

Held_Tree_Mount_Request :: struct {
	run, attempt: dd.ID,
	request: dd.Digest,
	prior: ^Held_Tree_Mount_Pins,
}

// parent is borrowed for the callback only. leaf is one exact component.
// The file reader independently opens, reads, revalidates and closes
// the named file. Metadata scope text and parent are synchronous borrows.
// content is set for a local walk; a mount is bound by the frozen subject.
Held_Tree_File_Request :: struct {
	parent: posix.FD,
	leaf: cstring,
	id: dd.Root_ID,
	identity: Held_Metadata_Identity,
	kind: image.Inventory_Kind,
	role: dd.Role,
	mode: u16,
	max_bytes: u64,
	content: Held_Tree_Content_Pin,
	scope: Held_Metadata_Scope,
	policy: Held_Metadata_Policy,
	creation: Held_Metadata_Pin,
	ticket: Held_Metadata_Ticket,
	ticket_check: Held_Metadata_Ticket_Check,
}

Held_Tree_File_Observation :: struct {
	id: dd.Root_ID,
	length: u64,
	digest: dd.Digest,
	bytes: []u8,
}

// Synchronous. Returned bytes borrow observer storage until the next observe
// call or until the walk returns, whichever comes first.
Held_Tree_Observer :: struct {
	data: rawptr,
	observe: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, Held_Tree_Failure),
}

Held_Tree_Member :: struct {
	row: image.Inventory_Member,
	id: dd.Root_ID,
}

// A structural observation only. Final and final_digest exist only in .Final.
// Keep this owner by value, move by clearing its source, and destroy by pointer.
// Member paths are static. The final attribute name and executable slices are
// owned by this result and are independent of the callback and layout storage.
Held_Tree :: struct {
	phase: Held_Tree_Phase,
	parent_id, app_id: dd.Root_ID,
	count: int,
	members: [image.MAX_FINAL_MEMBERS]Held_Tree_Member,
	final: image.Final_Inventory,
	final_digest: dd.Digest,
	mount_pins: Held_Tree_Mount_Pins,
	executables: [dd.Role][]u8,
	_allocator: mem.Allocator,
}

held_tree_destroy :: proc(tree: ^Held_Tree) {
	_ = held_tree_release(tree)
}

@(private)
held_tree_release :: proc(tree: ^Held_Tree) -> dd.Error {
	if tree == nil do return .None
	cleanup: dd.Error
	if tree.final.attribute.name != "" && delete(tree.final.attribute.name, tree._allocator) != nil {
		cleanup = .IO
	}
	for bytes in tree.executables {
		if bytes != nil && delete(bytes, tree._allocator) != nil do cleanup = .IO
	}
	tree^ = {}
	return cleanup
}

// The caller owns both descriptors, the immutable expectations, and the
// exclusive custody lease throughout. Noko.app is the only entry in parent,
// which is the exact named enclosing directory below pins.root.
observe_held_app_tree :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, pins: ^Held_Tree_Pins,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	return held_tree_observe_app(parent, parent_id, app_id, stage, layout, phase, pins, observer, allocator, false, nil)
}

@(private)
held_tree_observe_app :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, pins: ^Held_Tree_Pins,
	observer: Held_Tree_Observer, allocator: mem.Allocator, $checked: bool, c: ^Read_Checks,
) -> (Held_Tree, Held_Tree_Failure) {
	if pins == nil do return {}, {primary = .Pin}
	return held_tree_observe(parent, parent_id, app_id, stage, layout, phase, observer, allocator,
		{run = pins.run, attempt = pins.attempt, request = pins.request}, pins, {}, checked, c)
}

// mount is the independently pinned read-only mounted root. A later walk of
// the same attachment takes prior from the first result. The caller checks
// the backing image, attachment and Apple verification under its lease.
observe_held_mount_tree :: proc(
	mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest, request: Held_Tree_Mount_Request,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, Held_Tree_Failure) {
	return held_tree_observe_mount(mount, mount_id, app_id, stage, layout, frozen_digest, request, observer, allocator, false, nil)
}

@(private)
held_tree_observe_mount :: proc(
	mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest, request: Held_Tree_Mount_Request,
	observer: Held_Tree_Observer, allocator: mem.Allocator, $checked: bool, c: ^Read_Checks,
) -> (Held_Tree, Held_Tree_Failure) {
	if frozen_digest == (dd.Digest{}) do return {}, {primary = .Pin}
	if prior := request.prior; prior != nil &&
	   (prior.run != request.run || prior.attempt != request.attempt || prior.request != request.request ||
	    prior.frozen_digest != frozen_digest) {
		return {}, {primary = .Pin}
	}
	return held_tree_observe(mount, mount_id, app_id, stage, layout, .Final, observer, allocator,
		request, nil, frozen_digest, checked, c)
}

Held_Tree_Slot :: enum { App, Contents, Ticket, Plist, MacOS, CLI, Main, Storage, Resources, Icon, Signature, Seal }

@(private)
Held_Tree_Spec :: struct {
	parent: Held_Tree_Slot,
	leaf: cstring,
	path: string,
	kind: image.Inventory_Kind,
	mode: u16,
	role: dd.Role,
}

// Byte-sorted app-relative paths. Each element is reached via its parent fd.
@(private)
HELD_TREE_LAYOUT :: [Held_Tree_Slot]Held_Tree_Spec{
	.App        = {.App,        dd.BUNDLE_NAME, "", .Directory, 0o755, .App},
	.Contents   = {.App,        "Contents", "Contents", .Directory, 0o755, .App},
	.Ticket     = {.Contents,   "CodeResources", image.APP_TICKET_FILE, .Ticket, 0o644, .App},
	.Plist      = {.Contents,   "Info.plist", "Contents/Info.plist", .Plist, 0o644, .App},
	.MacOS      = {.Contents,   "MacOS", "Contents/MacOS", .Directory, 0o755, .App},
	.CLI        = {.MacOS,      "noko", "Contents/MacOS/noko", .Executable, 0o755, .CLI},
	.Main       = {.MacOS,      "noko-app", "Contents/MacOS/noko-app", .Executable, 0o755, .App},
	.Storage    = {.MacOS,      "noko-storage", "Contents/MacOS/noko-storage", .Executable, 0o755, .Storage},
	.Resources  = {.Contents,   "Resources", "Contents/Resources", .Directory, 0o755, .App},
	.Icon       = {.Resources,  "NokoAppIcon.icns", "Contents/Resources/NokoAppIcon.icns", .Icon, 0o644, .App},
	.Signature  = {.Contents,   "_CodeSignature", "Contents/_CodeSignature", .Directory, 0o755, .App},
	.Seal       = {.Signature,  "CodeResources", image.APP_SEAL_PATH, .Seal, 0o644, .App},
}
#assert(len(HELD_TREE_LAYOUT) == image.MAX_FINAL_MEMBERS)

@(private)
held_tree_spec :: proc(slot: Held_Tree_Slot) -> Held_Tree_Spec {
	layout := HELD_TREE_LAYOUT
	return layout[slot]
}

@(private)
Held_Tree_Node :: struct {
	open: bool,
	fd: posix.FD,
	stat: posix.stat_t,
	row: image.Inventory_Member,
	inodes: [Held_Tree_Slot]u64,
}

@(private)
Held_Tree_Walk :: struct {
	nodes: [Held_Tree_Slot]Held_Tree_Node,
	parent: posix.FD,
	parent_stat, root_stat: posix.stat_t,
	enclosing_leaf: [image.MAX_INVENTORY_PATH + 1]u8,
	pins: ^Held_Tree_Pins,
	mount: Held_Tree_Mount_Request,
	ticket_check: Held_Metadata_Ticket_Check,
	cleanup: dd.Error,
	include_ticket, has_attribute: bool,
	attribute_slot: Held_Tree_Slot,
	attribute_name: string,
	attribute: image.Inventory_Attribute,
	owner: posix.uid_t,
	device: u64,
	observer: Held_Tree_Observer,
	result: Held_Tree,
}

@(private)
held_tree_limit :: proc(kind: image.Inventory_Kind) -> u64 {
	switch kind {
	case .Executable: return dd.MAX_IMAGE_BYTES
	case .Icon: return dd.MAX_ICON_BYTES
	case .Plist, .Seal, .Ticket: return dd.MAX_RECORD_BYTES
	case .Invalid, .Directory: return 0
	}
	return 0
}

@(private)
held_tree_layout :: proc(walk: ^Held_Tree_Walk, layout: image.Inventory_Layout) -> dd.Error {
	switch layout.ticket {
	case .Separate_File:
		if layout.attribute_path != "" || layout.attribute_name != "" do return .Unsupported
		walk.include_ticket = walk.result.phase == .Final
	case .Attribute:
		if layout.attribute_name == "" do return .Unsupported
		for spec, slot in HELD_TREE_LAYOUT {
			if slot != .Ticket && spec.path == layout.attribute_path {
				walk.attribute_slot = slot
				walk.attribute_name = layout.attribute_name
				walk.has_attribute = walk.result.phase == .Final
				return .None
			}
		}
		return .Unsupported
	case .Invalid: return .Unsupported
	case: return .Unsupported
	}
	return .None
}

@(private)
held_tree_record_file :: proc(
	walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, parent: posix.FD, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	node := &walk.nodes[slot]
	spec := held_tree_spec(slot)
	identity := held_tree_identity(node.stat)
	id := identity.id
	limit := held_tree_limit(spec.kind)
	path: [image.MAX_INVENTORY_PATH]u8
	scope := held_tree_scope(walk, slot, &path)
	ticket, check := held_tree_ticket(walk, slot, scope)
	pin := held_tree_node_pin(walk, slot)
	request := Held_Tree_File_Request{
		parent, spec.leaf, id, identity, spec.kind, spec.role, spec.mode, limit,
		pin.content, scope, pin.policy, pin.creation, ticket, check,
	}
	if err := held_tree_walk_recheck(walk, checked, c); err != .None || walk.cleanup != .None do return err
	if !read_tree_progress(checked, c, 1) do return .Invalid
	got, failure := walk.observer.observe(walk.observer.data, request)
	if failure.cleanup != .None do walk.cleanup = failure.cleanup
	if failure != {} do return failure.primary
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if err := held_tree_walk_edge(walk, slot, checked, c); err != .None || walk.cleanup != .None do return err
	if got.id != id do return .Identity
	if got.length == 0 || got.length > limit || got.length != u64(len(got.bytes)) ||
	   got.length != u64(node.stat.st_size) {
		return .Bounds
	}
	digest: dd.Digest
	when checked {
		outcome: Engine_Outcome
		digest, outcome = read_digest(c, got.bytes)
		if engine_bad(outcome) do return .Invalid
	} else {
		digest = held_tree_hash(got.bytes)
	}
	if got.digest == (dd.Digest{}) || digest != got.digest do return .Pin
	if walk.pins != nil && pin.content != (Held_Tree_Content_Pin{got.length, digest}) do return .Pin
	when checked {
		if err := read_tree_match_bytes(c, node.fd, got.bytes); err != .None do return err
	} else {
		if err := held_tree_match_bytes(node.fd, got.bytes); err != .None do return err
	}
	if err := held_tree_walk_recheck(walk, checked, c); err != .None || walk.cleanup != .None do return err
	if spec.kind == .Executable {
		when checked {
			// lifetime: the loader and clone borrow got.bytes before another observer invocation.
			ok, err := local.release_valid_image_checked(got.bytes, {c, read_veto})
			if err != .None {
				// The full veto stays in c. A loader refusal without a veto keeps its own error.
				if c != nil && c.stopped do return .Invalid
				return err
			}
			if !ok do return .Image
			if clone := read_tree_walk_clone(c, &walk.result, spec.role, got.bytes); clone != .None do return clone
		} else {
			if !local.release_valid_image(got.bytes) do return .Image
			bytes, allocation := slice.clone(got.bytes, walk.result._allocator)
			if allocation != nil do return .Allocation
			walk.result.executables[spec.role] = bytes
		}
	}
	node.row.length, node.row.digest = got.length, digest
	return .None
}

@(private)
held_tree_visit :: proc(
	walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, parent: posix.FD, inode: u64, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	spec := held_tree_spec(slot)
	node := &walk.nodes[slot]
	is_dir := spec.kind == .Directory
	id := dd.Root_ID{walk.device, inode}
	limit := held_tree_limit(spec.kind)
	when checked {
		opened, failure := read_tree_open_node(c, parent, spec.leaf, is_dir, spec.mode, id, walk.owner, limit)
		if failure != {} {
			walk.cleanup = failure.cleanup
			return failure.primary
		}
		node^ = opened
	} else {
		if err := held_tree_open_node(node, parent, spec.leaf, is_dir, spec.mode, id, walk.owner, limit); err != .None {
			return err
		}
	}
	if walk.mount.prior != nil && !held_tree_stable(walk.mount.prior.members[slot], node.stat) do return .Identity
	for other, other_slot in walk.nodes {
		if other_slot != slot && other.open && held_tree_identity(other.stat).id == held_tree_identity(node.stat).id {
			return .Identity
		}
	}
	node.row = {path = spec.path, kind = spec.kind, role = spec.role, mode = spec.mode}
	when checked {
		if metadata := read_tree_check_node_metadata(c, walk, slot); metadata != {} do return metadata.primary
	} else {
		if err := held_tree_check_node_metadata(walk, slot); err != .None || walk.cleanup != .None do return err
	}
	if !is_dir do return .None

	when checked {
		inodes, scan := read_tree_list(c, walk, node.fd, slot)
		if scan != {} do return scan.primary
		node.inodes = inodes
	} else {
		inodes, scan := held_tree_list(walk, node.fd, slot)
		if scan != .None || walk.cleanup != .None do return scan
		node.inodes = inodes
	}
	if err := held_tree_walk_edge(walk, slot, checked, c); err != .None || walk.cleanup != .None do return err
	for child_inode, child in node.inodes {
		if child_inode == 0 do continue
		if visit_err := held_tree_visit(walk, child, node.fd, child_inode, checked, c); visit_err != .None || walk.cleanup != .None {
			return visit_err
		}
	}
	return .None
}

// The stage was separately admitted. Match its closed slot shape and immutable
// measurements even for the pre-ticket tree, which has no canonical final form.
@(private)
held_tree_match_stage :: proc(walk: ^Held_Tree_Walk, stage: ^dd.Bundle) -> dd.Error {
	at := 0
	for node, slot in walk.nodes {
		if slot == .App || slot == .Ticket || slot == .Signature || slot == .Seal do continue
		row := node.row
		source := stage.members[at]
		at += 1
		kind: dd.Member_Kind
		switch row.kind {
		case .Directory: kind = .Directory
		case .Executable: kind = .Executable
		case .Plist: kind = .Plist
		case .Icon: kind = .Icon
		case .Invalid, .Seal, .Ticket: return .Membership
		}
		if source.name != row.path || source.kind != kind || source.mode != row.mode ||
		   source.role != row.role {
			return .Pin
		}
		if kind == .Executable {
			if source.length == 0 || source.length > dd.MAX_IMAGE_BYTES || source.digest == {} do return .Pin
		} else if source.length != row.length || source.digest != row.digest {
			return .Pin
		}
	}
	return .None
}

@(private)
held_tree_finish :: proc(walk: ^Held_Tree_Walk, stage: ^dd.Bundle, layout: image.Inventory_Layout,
                         frozen_digest: dd.Digest, $checked: bool, c: ^Read_Checks) -> dd.Error {
	// Stage and row capture are fixed at the closed layout size.
	if !read_tree_progress(checked, c, 1) do return .Invalid
	if err := held_tree_match_stage(walk, stage); err != .None do return err
	if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) do return .Invalid
	rows: [image.MAX_FINAL_MEMBERS]image.Inventory_Member
	for node in walk.nodes {
		if !node.open do continue
		at := walk.result.count
		rows[at] = node.row
		walk.result.members[at] = {node.row, held_tree_identity(node.stat).id}
		walk.result.count += 1
	}
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if walk.result.phase == .Pre_Ticket do return .None

	attrs := []image.Inventory_Attribute{walk.attribute} if walk.has_attribute else nil
	normalized := layout
	if walk.has_attribute do normalized.attribute_path = held_tree_spec(walk.attribute_slot).path
	// One fixed inventory pass per unit. The layout bounds every member
	// comparison, and inventory_subject also hashes its small canonical wire.
	if !read_tree_progress(checked, c, 1) do return .Invalid
	final, err := image.freeze_inventory(stage, normalized, rows[:walk.result.count], attrs)
	if err != .None do return err
	if !read_tree_progress(checked, c, 0) || !read_tree_progress(checked, c, 1) do return .Invalid
	digest, subject_err := image.inventory_subject(stage, normalized, &final)
	if subject_err != .None do return subject_err
	if frozen_digest != (dd.Digest{}) && frozen_digest != digest do return .Pin
	if !read_tree_progress(checked, c, 0) do return .Invalid
	if walk.has_attribute {
		if !read_tree_progress(checked, c, 1) do return .Invalid
		name, allocation := strings.clone(final.attribute.name, walk.result._allocator)
		if allocation != nil do return .Allocation
		final.attribute.name = name
	}
	walk.result.final, walk.result.final_digest = final, digest
	return .None if read_tree_progress(checked, c, 0) else .Invalid
}

@(private)
held_tree_observe :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, observer: Held_Tree_Observer,
	allocator: mem.Allocator, scope: Held_Tree_Mount_Request, pins: ^Held_Tree_Pins, frozen_digest: dd.Digest,
	$checked: bool, c: ^Read_Checks,
) -> (Held_Tree, Held_Tree_Failure) {
	if parent < 0 || observer.observe == nil || stage == nil || allocator.procedure == nil ||
	   (phase != .Final && phase != .Pre_Ticket) {
		return {}, {primary = .Invalid}
	}
	if parent_id.device == 0 || parent_id.inode == 0 || app_id.inode == 0 ||
	   app_id.device != parent_id.device || app_id == parent_id ||
	   scope.run == {} || scope.attempt == {} || scope.request == {} {
		return {}, {primary = .Pin}
	}

	walk := Held_Tree_Walk{
		parent = parent, pins = pins, mount = scope, device = parent_id.device, observer = observer,
		result = {phase = phase, parent_id = parent_id, app_id = app_id, _allocator = allocator},
	}
	if err := held_tree_layout(&walk, layout); err != .None do return {}, {primary = err}

	err: dd.Error
	when checked {
		err = read_tree_begin(c, &walk).primary
	} else {
		err = held_tree_begin(&walk)
	}
	if err == .None && walk.cleanup == .None do err = held_tree_visit(&walk, .App, parent, app_id.inode, checked, c)
	if err == .None && walk.cleanup == .None {
		for node, slot in walk.nodes {
			if !node.open || node.row.kind == .Directory do continue
			spec := held_tree_spec(slot)
			err = held_tree_record_file(&walk, slot, walk.nodes[spec.parent].fd, checked, c)
			if err != .None || walk.cleanup != .None do break
		}
	}
	if err == .None && walk.cleanup == .None do err = held_tree_finish(&walk, stage, layout, frozen_digest, checked, c)
	if err == .None && walk.cleanup == .None do err = held_tree_walk_recheck(&walk, checked, c)
	if pins == nil && err == .None && walk.cleanup == .None && !read_tree_progress(checked, c, 1) do err = .Invalid
	if pins == nil && err == .None && walk.cleanup == .None {
		walk.result.mount_pins = {
			run = scope.run, attempt = scope.attempt, request = scope.request,
			frozen_digest = frozen_digest, root = walk.parent_stat,
		}
		for node, slot in walk.nodes do walk.result.mount_pins.members[slot] = node.stat
	}

	if err == .None && walk.cleanup == .None && !read_tree_progress(checked, c, 0) do err = .Invalid

	for i := len(walk.nodes) - 1; i >= 0; i -= 1 {
		node := &walk.nodes[Held_Tree_Slot(i)]
		if node.open && posix.close(node.fd) != .OK && walk.cleanup == .None do walk.cleanup = .IO
	}
	if err != .None || walk.cleanup != .None {
		when checked {
			released := held_tree_release(&walk.result)
			if walk.cleanup == .None do walk.cleanup = released
			return {}, read_tree_failure(c, err, walk.cleanup)
		} else {
			held_tree_destroy(&walk.result)
			return {}, {err, walk.cleanup}
		}
	}
	result := walk.result
	walk.result = {}
	return result, {}
}
