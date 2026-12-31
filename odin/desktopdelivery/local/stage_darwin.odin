#+build darwin
package deliverylocal

import "core:mem"
import "core:strings"
import "core:sys/posix"
import dd ".."

// Usage lines for the offline launcher command's help output.
BUILD_STAGE_USAGE :: `  build --version VERSION --build-number NUMBER
  stage --build BUILD_PIN
  inspect --bundle BUNDLE_PIN
`

@(private)
BUILD_RECORD :: "build.record"
@(private)
BUNDLE_RECORD :: "bundle.record"
@(private)
APP_NAMES :: [?]string{"Contents"}
@(private)
CONTENTS_NAMES :: [?]string{"Info.plist", "MacOS", "Resources"}
@(private)
MACOS_NAMES :: [?]string{"noko", "noko-app", "noko-storage"}
@(private)
RESOURCES_NAMES :: [?]string{"NokoAppIcon.icns"}
@(private)
BUILD_NAMES :: [?]string{BUILD_RECORD, "noko", "noko-app", "noko-storage"}
@(private)
STAGE_NAMES :: [?]string{dd.BUNDLE_NAME, BUNDLE_RECORD}

@(private)
Bundle_Dir :: enum { App, Contents, MacOS, Resources }
@(private)
BUNDLE_DIR_NAMES :: [Bundle_Dir]string{.App = dd.BUNDLE_NAME, .Contents = "Contents", .MacOS = "MacOS", .Resources = "Resources"}
@(private)
BUNDLE_DIR_PARENTS :: [Bundle_Dir]Bundle_Dir{.App = .App, .Contents = .App, .MacOS = .Contents, .Resources = .Contents}
@(private)
MEMBER_PARENT :: [dd.BUNDLE_MEMBER_COUNT]Bundle_Dir{
	.App, .Contents, .Contents, .MacOS, .MacOS, .MacOS, .Contents, .Resources,
}

@(private)
Bundle_Files :: struct {
	dirs: [Bundle_Dir]Node,
	held: bit_set[Bundle_Dir],
	made: [Bundle_Dir]dd.Root_ID,
	members: [dd.BUNDLE_MEMBER_COUNT]dd.Root_ID,
}

@(private)
bundle_dirs :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, create: bool) -> dd.Error {
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	for dir in Bundle_Dir {
		old := parent if dir == .App else tree.dirs[parents[dir]].fd
		buffer: [256]u8
		leaf := app if dir == .App else leaf_c(names[dir], &buffer)
		node: Node
		err: dd.Error
		if create {
			node, err = create_dir(old, leaf, &tree.made[dir])
		} else {
			node, err = open_node(old, leaf, DIR_MODE, 0o755)
		}
		if err != .None do return err
		tree.dirs[dir] = node
		tree.held += {dir}
	}
	return .None
}

@(private)
close_bundle_dirs :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, unchanged: bool) -> dd.Error {
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	err: dd.Error
	#reverse for node, i in tree.dirs {
		if i not_in tree.held do continue
		old := parent if i == .App else tree.dirs[parents[i]].fd
		buffer: [256]u8
		leaf := app if i == .App else leaf_c(names[i], &buffer)
		err = first_error(err, finish_node(old, leaf, node, unchanged, .None))
	}
	tree.held = {}
	return err
}

@(private)
member_leaf :: proc(name: string, buffer: ^[256]u8) -> cstring {
	return leaf_c(name[strings.last_index_byte(name, '/')+1:], buffer)
}

@(private)
verify_member :: proc(dir: posix.FD, member: dd.Member, version: string, number: u64) -> dd.Error {
	buffer: [256]u8
	leaf := member_leaf(member.name, &buffer)
	bytes, err := read_leaf(dir, leaf, member.mode, int(member.length), context.allocator)
	if err != .None do return err
	defer delete(bytes)
	if u64(len(bytes)) != member.length || hash_bytes(bytes) != member.digest do return .Pin
	#partial switch member.kind {
	case .Plist:
		plist: [4096]u8
		if string(bytes) != render_plist(version, number, plist[:]) do return .Metadata
	case .Icon:
		if !valid_icon(bytes) do return .Icon
	case .Executable:
		if !valid_image(bytes) do return .Image
	}
	return .None
}

@(private)
verify_tree :: proc(tree: ^Bundle_Files, bundle: ^dd.Bundle) -> dd.Error {
	app, contents, macos, resources := APP_NAMES, CONTENTS_NAMES, MACOS_NAMES, RESOURCES_NAMES
	expected := [Bundle_Dir][]string{.App = app[:], .Contents = contents[:], .MacOS = macos[:], .Resources = resources[:]}
	for names, dir in expected {
		if err := exact_names(tree.dirs[dir].fd, names); err != .None do return err
	}
	parents := MEMBER_PARENT
	for m, i in bundle.members {
		if m.kind == .Directory do continue
		err := verify_member(tree.dirs[parents[i]].fd, m, bundle.version, bundle.build_number)
		if err != .None do return err
	}
	return .None
}

@(private)
inspect_tree :: proc(parent: posix.FD, app: cstring, bundle: ^dd.Bundle) -> (dd.Root_ID, dd.Error) {
	tree: Bundle_Files
	err := bundle_dirs(&tree, parent, app, false)
	if err == .None do err = verify_tree(&tree, bundle)
	closed := close_bundle_dirs(&tree, parent, app, true)
	if closed != .None do return {}, closed
	if err != .None do return {}, err
	return identity(tree.dirs[.App].stat), .None
}

// Inspect a single application leaf against independently pinned canonical
// manifest bytes. The returned version borrows allocator storage. Application
// contents are never executed. Use this on both sides of the installer's copy.
inspect_at :: proc(parent: posix.FD, app: cstring, manifest: []u8, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Root_ID, dd.Outcome) {
	bundle, err := parse_bundle_record(manifest, pin)
	if err != .None do return {}, {}, refusal(err)
	id, inspected := inspect_tree(parent, app, &bundle)
	if inspected != .None do return {}, {}, refusal(inspected)
	kept, allocation := strings.clone(bundle.version, allocator)
	if allocation != nil do return {}, {}, refusal(.Allocation)
	bundle.version = kept
	return bundle, id, refusal(.None)
}

// Managed receipts live in the root, outside all movable app slots. The
// installer publishes this name exclusively before making a new slot usable.
// The returned leaf borrows the caller's buffer.
manifest_leaf :: proc(id: dd.ID, buffer: ^[64]u8) -> cstring {
	if id == {} || buffer == nil do return nil
	return pin_name("bundle-", id, buffer)
}

// Inspect an installed slot. The root must remain under launcher lifecycle
// custody while the caller uses the result.
inspect :: proc(root: ^Root, slot: dd.Slot, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	fd, _, err := root_descriptor(root)
	app := slot_leaf(slot)
	if err != .None do return {}, refusal(err)
	if app == nil || pin.generation == {} || pin.digest == {} do return {}, refusal(.Pin)
	name_buffer: [64]u8
	manifest, read_error := read_leaf(fd, manifest_leaf(pin.generation, &name_buffer), 0o600, dd.MAX_RECORD_BYTES, context.allocator)
	if read_error != .None do return {}, refusal(read_error)
	defer delete(manifest)
	bundle, _, outcome := inspect_at(fd, app, manifest, pin, allocator)
	_, _, refreshed := root_descriptor(root)
	if refreshed != .None {
		delete(bundle.version, allocator)
		return {}, refusal(refreshed)
	}
	return bundle, outcome
}

// Opens and inspects the staged generation container. The caller owns the fd
// and manifest allocation on success. The container holds exactly Noko.app and
// bundle.record. Reinspect copies with inspect_at before using them.
open_staged :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (posix.FD, []u8, dd.Outcome) {
	fd, _, err := workspace_descriptor(workspace)
	if err != .None do return -1, nil, refusal(err)
	if pin.generation == {} || pin.digest == {} do return -1, nil, refusal(.Pin)
	buffer: [64]u8
	leaf := pin_name("stage-", pin.generation, &buffer)
	box, opened := open_node(fd, leaf, DIR_MODE, 0o700)
	if opened != .None do return -1, nil, refusal(opened)
	names := STAGE_NAMES
	err = exact_names(box.fd, names[:])
	manifest: []u8
	if err == .None do manifest, err = read_leaf(box.fd, BUNDLE_RECORD, 0o600, dd.MAX_RECORD_BYTES, allocator)
	if err == .None {
		bundle, parsed := parse_bundle_record(manifest, pin)
		err = parsed
		if err == .None do _, err = inspect_tree(box.fd, dd.BUNDLE_NAME, &bundle)
	}
	if err == .None && !node_still_named(fd, leaf, box, true) do err = .Identity
	if err == .None do _, _, err = workspace_descriptor(workspace)
	if err != .None {
		delete(manifest, allocator)
		closed := close_fd(box.fd)
		outcome := refusal(err)
		outcome.cleanup = closed
		return -1, nil, outcome
	}
	return box.fd, manifest, refusal(.None)
}

inspect_staged :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	fd, bytes, outcome := open_staged(workspace, pin, context.allocator)
	if outcome.primary != .None do return {}, outcome
	bundle, err := parse_bundle_record(bytes, pin)
	closed := close_fd(fd)
	if err != .None || closed != .None {
		delete(bytes)
		outcome = refusal(err)
		outcome.cleanup = closed
		if err == .None do outcome.decision = .Recovery_Required
		return {}, outcome
	}
	version, allocation := strings.clone(bundle.version, allocator)
	delete(bytes)
	if allocation != nil do return {}, refusal(.Allocation)
	bundle.version = version
	return bundle, refusal(.None)
}

@(private)
copy_member :: proc(source, target: posix.FD, m: dd.Member, dest: cstring, id: ^dd.Root_ID) -> dd.Error {
	buffer: [256]u8
	leaf := leaf_c(m.name, &buffer)
	bytes, err := read_leaf(source, leaf, 0o755, dd.MAX_IMAGE_BYTES, context.allocator)
	if err != .None do return err
	defer delete(bytes)
	if u64(len(bytes)) != m.length || hash_bytes(bytes) != m.digest do return .Pin
	if !valid_image(bytes) do return .Image
	return write_leaf(target, dest, 0o755, bytes, id)
}

@(private)
populate_stage :: proc(workspace: ^Workspace, box, source: Node, build: ^dd.Build, icon: []u8, bundle: ^dd.Bundle, tree: ^Bundle_Files) -> dd.Error {
	err := bundle_dirs(tree, box.fd, dd.BUNDLE_NAME, true)
	if err != .None do return err
	bundle.members = BUNDLE_LAYOUT
	plist_buffer: [4096]u8
	plist := transmute([]u8)render_plist(build.version, build.build_number, plist_buffer[:])
	parents := MEMBER_PARENT
	for &m, i in bundle.members {
		if cancelled(workspace) do return .Cancelled
		dir := tree.dirs[parents[i]].fd
		buffer: [256]u8
		leaf := member_leaf(m.name, &buffer)
		switch m.kind {
		case .Invalid: return .Membership
		case .Directory: continue
		case .Executable:
			recorded := build.members[m.role]
			m.length, m.digest = recorded.length, recorded.digest
			err = copy_member(source.fd, dir, recorded, leaf, &tree.members[i])
		case .Plist, .Icon:
			bytes := plist if m.kind == .Plist else icon
			m.length, m.digest = u64(len(bytes)), hash_bytes(bytes)
			err = write_leaf(dir, leaf, m.mode, bytes, &tree.members[i])
		}
		if err != .None do return err
	}
	#reverse for dir in tree.dirs {
		err = chmod_dir_sync(dir, 0o755)
		if err != .None do return err
	}
	bundle.tree_digest = tree_digest(bundle)
	return .None
}

@(private)
clean_partial_stage :: proc(box: Node, tree: ^Bundle_Files, manifest: dd.Root_ID) -> dd.Error {
	// Use only identities captured on creation, and never recurse into a
	// caller-selected or unknown object. Unknown names make rmdir fail closed.
	member_parents := MEMBER_PARENT
	for m, i in BUNDLE_LAYOUT {
		id := tree.members[i]
		if id == {} do continue
		dir := member_parents[i]
		buffer: [256]u8
		if err := remove_known(tree.dirs[dir].fd, member_leaf(m.name, &buffer), FILE_MODE, id); err != .None do return err
	}
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	#reverse for _, dir in tree.dirs {
		if tree.made[dir] == {} do continue
		old := box.fd if dir == .App else tree.dirs[parents[dir]].fd
		buffer: [256]u8
		if err := remove_known(old, leaf_c(names[dir], &buffer), DIR_MODE, tree.made[dir]); err != .None do return err
	}
	return remove_known(box.fd, BUNDLE_RECORD, FILE_MODE, manifest)
}

@(private)
operation_outcome :: proc(id: dd.ID, primary, cleanup: dd.Error, moved: bool) -> dd.Outcome {
	outcome := refusal(primary)
	outcome.cleanup = cleanup
	if moved && primary == .None && cleanup == .None {
		outcome.publication = .Committed
	} else if moved || primary == .Recovery_Required || cleanup != .None {
		outcome.decision = .Recovery_Required
		outcome.publication = .Recovery_Required
		outcome.transaction = id
		if id != {} do outcome.remaining = {.Candidate}
	}
	return outcome
}

// Publish one verified private app generation and return the external pin.
// The caller must pass the independently supplied build pin and icon digest.
stage :: proc(workspace: ^Workspace, build_pin: dd.Build_Pin, metadata: dd.Metadata) -> (dd.Bundle_Pin, dd.Outcome) {
	if build_pin.generation == {} || build_pin.digest == {} do return {}, refusal(.Pin)
	if len(metadata.icon) > dd.MAX_ICON_BYTES || metadata.icon_digest == {} ||
		hash_bytes(metadata.icon) != metadata.icon_digest || !valid_icon(metadata.icon) {return {}, refusal(.Icon)}
	lock, err := work_lock(workspace)
	if err != .None do return {}, refusal(err)
	pin, outcome := stage_locked(workspace, lock, build_pin, metadata.icon)
	closed := close_fd(lock)
	if closed != .None {
		failed_id := pin.generation if pin.generation != {} else outcome.transaction
		return {}, operation_outcome(failed_id, outcome.primary, closed, outcome.publication == .Committed)
	}
	return pin, outcome
}

@(private)
stage_locked :: proc(workspace: ^Workspace, parent: posix.FD, build_pin: dd.Build_Pin, icon: []u8) -> (dd.Bundle_Pin, dd.Outcome) {
	source_name: [64]u8
	source_leaf := pin_name("build-", build_pin.generation, &source_name)
	source, opened := open_node(parent, source_leaf, DIR_MODE, 0o700)
	if opened != .None do return {}, refusal(opened)
	pin, outcome := stage_from_build(workspace, parent, source, source_leaf, build_pin, icon)
	closed := finish_node(parent, source_leaf, source, true, .None)
	if closed != .None {
		failed_id := pin.generation if pin.generation != {} else outcome.transaction
		return {}, operation_outcome(failed_id, outcome.primary, closed, outcome.publication == .Committed)
	}
	return pin, outcome
}

@(private)
stage_from_build :: proc(workspace: ^Workspace, parent: posix.FD, source: Node, source_leaf: cstring, build_pin: dd.Build_Pin, icon: []u8) -> (dd.Bundle_Pin, dd.Outcome) {
	names := BUILD_NAMES
	if err := exact_names(source.fd, names[:]); err != .None do return {}, refusal(err)
	record, read_error := read_leaf(source.fd, BUILD_RECORD, 0o600, dd.MAX_RECORD_BYTES, context.allocator)
	if read_error != .None do return {}, refusal(read_error)
	defer delete(record)
	build, parsed := parse_build_record(record, build_pin)
	if parsed != .None do return {}, refusal(parsed)
	if err := consume_workspace(workspace, {verb = .Stage, build = build_pin}); err != .None do return {}, refusal(err)
	id := fresh_id()
	if id == {} do return {}, refusal(.IO)
	pending_name, final_name: [64]u8
	pending := pin_name(".stage-", id, &pending_name)
	final := pin_name("stage-", id, &final_name)
	box_id: dd.Root_ID
	box, created := create_dir(parent, pending, &box_id)
	if created != .None do return {}, operation_outcome(id, created, .None, false)
	tree: Bundle_Files
	bundle := dd.Bundle{build_digest = build_pin.digest, version = build.version, build_number = build.build_number}
	err := populate_stage(workspace, box, source, &build, icon, &bundle, &tree)
	if err == .None && !node_still_named(parent, source_leaf, source, true) do err = .Stale
	closed := close_bundle_dirs(&tree, box.fd, dd.BUNDLE_NAME, false)
	if closed != .None do err = .Recovery_Required
	if err == .None do _, err = inspect_tree(box.fd, dd.BUNDLE_NAME, &bundle)
	cleanup: dd.Error
	if err == .None do err, cleanup = probe_bundle(workspace, box.fd, id, bundle.version)
	if err == .None && cleanup == .None do _, err = inspect_tree(box.fd, dd.BUNDLE_NAME, &bundle)
	if err == .None && !node_still_named(parent, source_leaf, source, true) do err = .Stale

	manifest_id: dd.Root_ID
	pin := dd.Bundle_Pin{generation = id}
	if err == .None && cleanup == .None do pin.digest, err = seal_stage(box.fd, id, &bundle, &manifest_id)
	if err == .None && cleanup == .None {
		if _, _, refreshed := workspace_descriptor(workspace); refreshed != .None do err = .Recovery_Required
	}
	if err == .None && cancelled(workspace) do err = .Cancelled
	moved := false
	if err == .None && cleanup == .None do moved, err = publish_generation(parent, pending, final, box)
	if !moved && err != .Recovery_Required && cleanup == .None {
		// Reopen only the same captured directory identities for partial cleanup.
		cleanup = cleanup_stage_dirs(box, &tree, manifest_id)
	}
	cleanup = first_error(cleanup, close_fd(box.fd))
	if !moved && err != .Recovery_Required && cleanup == .None {
		cleanup = remove_known(parent, pending, DIR_MODE, box_id)
	}
	outcome := operation_outcome(id, err, cleanup, moved)
	if outcome.publication != .Committed do return {}, outcome
	return pin, outcome
}

@(private)
seal_stage :: proc(fd: posix.FD, id: dd.ID, bundle: ^dd.Bundle, manifest_id: ^dd.Root_ID) -> (dd.Digest, dd.Error) {
	buffer: [4096]u8
	manifest := write_bundle_record(buffer[:], id, bundle)
	if manifest == nil do return {}, .Record
	err := write_leaf(fd, BUNDLE_RECORD, 0o600, manifest, manifest_id)
	names := STAGE_NAMES
	if err == .None do err = exact_names(fd, names[:])
	if err == .None do err = sync_fd(fd)
	if err != .None do return {}, err
	return hash_bytes(manifest), .None
}

@(private)
cleanup_stage_dirs :: proc(box: Node, tree: ^Bundle_Files, manifest: dd.Root_ID) -> dd.Error {
	err: dd.Error
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	for dir in Bundle_Dir {
		if tree.made[dir] == {} do continue
		old := box.fd if dir == .App else tree.dirs[parents[dir]].fd
		buffer: [256]u8
		node, opened := open_node(old, leaf_c(names[dir], &buffer), DIR_MODE, 0)
		if opened != .None {
			err = opened
			break
		}
		tree.dirs[dir] = node
		tree.held += {dir}
		if identity(node.stat) != tree.made[dir] {
			err = .Recovery_Required
			break
		}
	}
	if err == .None do err = validate_partial_stage(box, tree, manifest)
	if err == .None do err = clean_partial_stage(box, tree, manifest)
	#reverse for node, dir in tree.dirs {
		if dir in tree.held do err = first_error(err, close_fd(node.fd))
	}
	tree.held = {}
	return err
}

@(private)
validate_partial_stage :: proc(box: Node, tree: ^Bundle_Files, manifest: dd.Root_ID) -> dd.Error {
	generation := [?]Owned_Leaf{
		{dd.BUNDLE_NAME, DIR_MODE, tree.made[.App]}, {BUNDLE_RECORD, FILE_MODE, manifest},
	}
	err := verify_owned_children(box.fd, generation[:])
	if err != .None do return err
	for node, dir in tree.dirs {
		if dir not_in tree.held do continue
		items: [3]Owned_Leaf
		switch dir {
		case .App: items[0] = {"Contents", DIR_MODE, tree.made[.Contents]}
		case .Contents:
			items = {
				{"Info.plist", FILE_MODE, tree.members[1]}, {"MacOS", DIR_MODE, tree.made[.MacOS]},
				{"Resources", DIR_MODE, tree.made[.Resources]},
			}
		case .MacOS:
			items = {
				{"noko", FILE_MODE, tree.members[3]}, {"noko-app", FILE_MODE, tree.members[4]},
				{"noko-storage", FILE_MODE, tree.members[5]},
			}
		case .Resources: items[0] = {"NokoAppIcon.icns", FILE_MODE, tree.members[7]}
		}
		err = verify_owned_children(node.fd, items[:])
		if err != .None do return err
	}
	return .None
}
