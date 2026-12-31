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

// parent is borrowed for the callback only. leaf is one exact component.
// The file reader must independently open, read, revalidate and close the
// named file under this parent. ticket_attribute is the only permitted xattr
// (empty means none); the tree walker measures that metadata itself.
Held_Tree_File_Request :: struct {
	parent: posix.FD,
	leaf: cstring,
	id: dd.Root_ID,
	kind: image.Inventory_Kind,
	role: dd.Role,
	mode: u16,
	max_bytes: u64,
	ticket_attribute: string,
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
	observe: proc(data: rawptr, request: Held_Tree_File_Request) -> (Held_Tree_File_Observation, dd.Error),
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
	executables: [dd.Role][]u8,
	_allocator: mem.Allocator,
}

held_tree_destroy :: proc(tree: ^Held_Tree) {
	if tree == nil do return
	if tree.final.attribute.name != "" do delete(tree.final.attribute.name, tree._allocator)
	for bytes in tree.executables {
		if bytes != nil do delete(bytes, tree._allocator)
	}
	tree^ = {}
}

// The caller owns parent and keeps it pinned under exclusive custody. Noko.app
// must be the only entry in parent. Keep other work outside this source folder.
// stage must be the admitted Darwin bundle and remain immutable for the call.
observe_held_app_tree :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, dd.Error) {
	return held_tree_observe(parent, parent_id, app_id, stage, layout, phase, observer, allocator, {})
}

// mount is the independently pinned mounted root, held by the caller. This
// checks the read-only filesystem, exact root contents and frozen app subject.
// Device/backing image association and Apple verification belong to the caller.
observe_held_mount_tree :: proc(
	mount: posix.FD, mount_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, frozen_digest: dd.Digest,
	observer: Held_Tree_Observer, allocator: mem.Allocator,
) -> (Held_Tree, dd.Error) {
	if frozen_digest == (dd.Digest{}) do return {}, .Pin
	return held_tree_observe(mount, mount_id, app_id, stage, layout, .Final, observer, allocator, frozen_digest)
}

@(private)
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
}

@(private)
Held_Tree_Walk :: struct {
	nodes: [Held_Tree_Slot]Held_Tree_Node,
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
		if !held_tree_attribute_name_valid(layout.attribute_name) do return .Unsupported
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
held_tree_expected_attribute :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> string {
	return walk.attribute_name if walk.has_attribute && slot == walk.attribute_slot else ""
}

@(private)
held_tree_record_file :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, parent: posix.FD) -> dd.Error {
	node := &walk.nodes[slot]
	spec := held_tree_spec(slot)
	id := held_tree_identity(node.stat)
	limit := held_tree_limit(spec.kind)
	request := Held_Tree_File_Request{
		parent, spec.leaf, id, spec.kind, spec.role, spec.mode, limit, held_tree_expected_attribute(walk, slot),
	}
	got, err := walk.observer.observe(walk.observer.data, request)
	if err != .None do return err
	if got.id != id do return .Identity
	if got.length == 0 || got.length > limit || got.length != u64(len(got.bytes)) ||
	   got.length != u64(node.stat.st_size) {
		return .Bounds
	}
	digest := held_tree_hash(got.bytes)
	if got.digest == (dd.Digest{}) || digest != got.digest do return .Pin
	if spec.kind == .Executable {
		if !local.release_valid_image(got.bytes) do return .Image
		bytes, allocation := slice.clone(got.bytes, walk.result._allocator)
		if allocation != nil do return .Allocation
		walk.result.executables[spec.role] = bytes
	}
	node.row.length, node.row.digest = got.length, digest
	return .None
}

@(private)
held_tree_visit :: proc(walk: ^Held_Tree_Walk, slot: Held_Tree_Slot, parent: posix.FD, inode: u64) -> dd.Error {
	spec := held_tree_spec(slot)
	node := &walk.nodes[slot]
	is_dir := spec.kind == .Directory
	err := held_tree_open_node(node, parent, spec.leaf, is_dir, spec.mode,
	                           {walk.device, inode}, walk.owner, held_tree_limit(spec.kind))
	if err != .None do return err
	for other, other_slot in walk.nodes {
		if other_slot != slot && other.open && held_tree_identity(other.stat) == held_tree_identity(node.stat) {
			return .Identity
		}
	}
	node.row = {path = spec.path, kind = spec.kind, role = spec.role, mode = spec.mode}
	name := held_tree_expected_attribute(walk, slot)
	attribute, metadata_err := held_tree_metadata(node.fd, spec.path, name, walk.result._allocator)
	if metadata_err != .None do return metadata_err
	if name != "" do walk.attribute = attribute
	if !is_dir do return held_tree_record_file(walk, slot, parent)

	inodes, scan := held_tree_list(node.fd, slot, walk.include_ticket, false)
	if scan != .None do return scan
	for child_inode, child in inodes {
		if child_inode == 0 do continue
		if visit_err := held_tree_visit(walk, child, node.fd, child_inode); visit_err != .None do return visit_err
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
                         frozen_digest: dd.Digest) -> dd.Error {
	if err := held_tree_match_stage(walk, stage); err != .None do return err
	rows: [image.MAX_FINAL_MEMBERS]image.Inventory_Member
	for node in walk.nodes {
		if !node.open do continue
		at := walk.result.count
		rows[at] = node.row
		walk.result.members[at] = {node.row, held_tree_identity(node.stat)}
		walk.result.count += 1
	}
	if walk.result.phase == .Pre_Ticket do return .None

	attrs := []image.Inventory_Attribute{walk.attribute} if walk.has_attribute else nil
	normalized := layout
	if walk.has_attribute do normalized.attribute_path = held_tree_spec(walk.attribute_slot).path
	final, err := image.freeze_inventory(stage, normalized, rows[:walk.result.count], attrs)
	if err != .None do return err
	digest, subject_err := image.inventory_subject(stage, normalized, &final)
	if subject_err != .None do return subject_err
	if frozen_digest != (dd.Digest{}) && frozen_digest != digest do return .Pin
	if walk.has_attribute {
		name, allocation := strings.clone(final.attribute.name, walk.result._allocator)
		if allocation != nil do return .Allocation
		final.attribute.name = name
	}
	walk.result.final, walk.result.final_digest = final, digest
	return .None
}

@(private)
held_tree_observe :: proc(
	parent: posix.FD, parent_id, app_id: dd.Root_ID, stage: ^dd.Bundle,
	layout: image.Inventory_Layout, phase: Held_Tree_Phase, observer: Held_Tree_Observer,
	allocator: mem.Allocator, frozen_digest: dd.Digest,
) -> (Held_Tree, dd.Error) {
	if parent < 0 || observer.observe == nil || stage == nil || allocator.procedure == nil ||
	   (phase != .Final && phase != .Pre_Ticket) {
		return {}, .Invalid
	}
	if parent_id.device == 0 || parent_id.inode == 0 || app_id.inode == 0 ||
	   app_id.device != parent_id.device || app_id == parent_id {
		return {}, .Pin
	}

	mounted := frozen_digest != (dd.Digest{})
	walk := Held_Tree_Walk{
		device = parent_id.device,
		observer = observer,
		result = {phase = phase, parent_id = parent_id, app_id = app_id, _allocator = allocator},
	}
	if err := held_tree_layout(&walk, layout); err != .None do return {}, err

	before, parent_err := held_tree_check_parent(parent, parent_id, app_id, mounted, allocator)
	if parent_err != .None do return {}, parent_err
	walk.owner = posix.geteuid()
	if mounted {
		// A mounted volume may preserve root ownership, or map it to the user.
		app: posix.stat_t
		if err := held_tree_named(parent, dd.BUNDLE_NAME, &app); err != .None do return {}, err
		if app.st_uid != 0 && app.st_uid != walk.owner do return {}, .Identity
		walk.owner = app.st_uid
	}

	err := held_tree_visit(&walk, .App, parent, app_id.inode)
	if err == .None do err = held_tree_finish(&walk, stage, layout, frozen_digest)
	if err == .None do err = held_tree_recheck(&walk, parent)
	if err == .None {
		after, check := held_tree_check_parent(parent, parent_id, app_id, mounted, allocator)
		err = check
		if err == .None && !held_tree_stable(before, after) do err = .Identity
	}

	for i := len(walk.nodes) - 1; i >= 0; i -= 1 {
		node := &walk.nodes[Held_Tree_Slot(i)]
		if node.open && posix.close(node.fd) != .OK do err = .Recovery_Required
	}
	if err != .None {
		held_tree_destroy(&walk.result)
		return {}, err
	}
	return walk.result, .None
}
