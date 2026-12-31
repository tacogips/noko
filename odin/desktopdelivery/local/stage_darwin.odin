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
	creation: Stage_Creation,
	cleanup: dd.Error,
}

@(private)
bundle_dirs :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, create: bool, device := u64(0)) -> dd.Error {
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	for dir in Bundle_Dir {
		old := parent if dir == .App else tree.dirs[parents[dir]].fd
		buffer: [256]u8
		leaf := app if dir == .App else leaf_c(names[dir], &buffer)
		node: Node
		err: dd.Error
		if create {
			index := stage_directory_index(dir)
			node.fd, err = stage_create_directory(old, leaf, device, &tree.creation, index, &tree.cleanup)
			if err == .None {
				tree.made[dir] = tree.creation.nodes[index].id
				if posix.fstat(node.fd, &node.stat) != .OK {
					tree.cleanup = first_error(tree.cleanup, close_fd(node.fd))
					return .Identity
				}
			}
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
stage_directory_index :: proc(dir: Bundle_Dir) -> int {
	indices := [Bundle_Dir]int{.App = 0, .Contents = 1, .MacOS = 3, .Resources = 7}
	return indices[dir]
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

@(private)
// The caller owns the result. The validated version still borrows its record.
clone_inspected_version :: proc(version: string, allocator: mem.Allocator) -> (string, dd.Error) {
	kept, allocation := strings.clone(version, allocator)
	// The nil allocator can return no storage without an error.
	if allocation != nil || kept == "" do return "", .Allocation
	if kept != version {
		delete(kept, allocator)
		return "", .Allocation
	}
	return kept, .None
}

// Inspect a single application leaf against independently pinned canonical
// manifest bytes. The caller owns the version in the supplied allocator.
// Use this on both sides of the installer's copy without executing the app.
inspect_at :: proc(parent: posix.FD, app: cstring, manifest: []u8, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Root_ID, dd.Outcome) {
	bundle, err := parse_bundle_record(manifest, pin)
	if err != .None do return {}, {}, refusal(err)
	id, inspected := inspect_tree(parent, app, &bundle)
	if inspected != .None do return {}, {}, refusal(inspected)
	kept, allocation := clone_inspected_version(bundle.version, allocator)
	if allocation != .None do return {}, {}, refusal(allocation)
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
	cleanup: dd.Error
	if err == .None && workspace.metadata_store != nil {
		creation, loaded := load_stage_metadata(workspace, pin, &cleanup)
		err = loaded
		if err == .None do err = verify_stage_tree(box.fd, dd.BUNDLE_NAME, identity(box.stat).device, &creation, &cleanup)
	}
	if err == .None && !node_still_named(fd, leaf, box, true) do err = .Identity
	if err == .None do _, _, err = workspace_descriptor(workspace)
	if err != .None || cleanup != .None {
		delete(manifest, allocator)
		closed := close_fd(box.fd)
		outcome := refusal(err)
		outcome.cleanup = first_error(cleanup, closed)
		if err == .Identity || outcome.cleanup != .None {
			outcome.decision, outcome.publication = .Recovery_Required, .Recovery_Required
		}
		return -1, nil, outcome
	}
	return box.fd, manifest, refusal(.None)
}

// Inspect a staged generation. The caller owns the version in the supplied allocator.
inspect_staged :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	fd, bytes, outcome := open_staged(workspace, pin, context.allocator)
	if outcome.primary != .None || outcome.cleanup != .None do return {}, outcome
	defer delete(bytes)
	bundle, err := parse_bundle_record(bytes, pin)
	closed := close_fd(fd)
	if err != .None || closed != .None {
		outcome = refusal(err)
		outcome.cleanup = closed
		if err == .None do outcome.decision = .Recovery_Required
		return {}, outcome
	}
	version, allocation := clone_inspected_version(bundle.version, allocator)
	if allocation != .None do return {}, refusal(allocation)
	bundle.version = version
	return bundle, refusal(.None)
}

@(private)
// The caller owns the returned allocation on success.
read_build_image :: proc(source: posix.FD, m: dd.Member, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	buffer: [256]u8
	leaf := leaf_c(m.name, &buffer)
	bytes, err := read_leaf(source, leaf, 0o755, dd.MAX_IMAGE_BYTES, allocator)
	if err != .None do return nil, err
	keep := false
	defer if !keep do delete(bytes, allocator)
	if u64(len(bytes)) != m.length || hash_bytes(bytes) != m.digest do return nil, .Pin
	if !valid_image(bytes) do return nil, .Image
	keep = true
	return bytes, .None
}

@(private)
preflight_build_images :: proc(workspace: ^Workspace, source: posix.FD, build: ^dd.Build, allocator: mem.Allocator) -> dd.Error {
	for m in BUNDLE_LAYOUT {
		if m.kind != .Executable do continue
		if cancelled(workspace) do return .Cancelled
		bytes, err := read_build_image(source, build.members[m.role], allocator)
		if err != .None do return err
		delete(bytes, allocator)
	}
	return .None
}

@(private)
copy_member :: proc(source, target: posix.FD, m: dd.Member, dest: cstring, device: u64, tree: ^Bundle_Files, index: int) -> dd.Error {
	allocator := context.allocator
	bytes, err := read_build_image(source, m, allocator)
	if err != .None do return err
	defer delete(bytes, allocator)
	return stage_write_member(target, dest, device, 0o755, bytes, &tree.creation, index+1, &tree.cleanup)
}

@(private)
populate_stage :: proc(workspace: ^Workspace, box, source: Node, build: ^dd.Build, icon: []u8, bundle: ^dd.Bundle, tree: ^Bundle_Files) -> dd.Error {
	device := identity(box.stat).device
	err := bundle_dirs(tree, box.fd, dd.BUNDLE_NAME, true, device)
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
			err = copy_member(source.fd, dir, recorded, leaf, device, tree, i)
		case .Plist, .Icon:
			bytes := plist if m.kind == .Plist else icon
			m.length, m.digest = u64(len(bytes)), hash_bytes(bytes)
			err = stage_write_member(dir, leaf, device, m.mode, bytes, &tree.creation, i+1, &tree.cleanup)
		}
		tree.members[i] = tree.creation.nodes[i+1].id
		if err != .None do return err
	}
	names, ancestors := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	#reverse for dir, kind in tree.dirs {
		parent := box.fd if kind == .App else tree.dirs[ancestors[kind]].fd
		buffer: [256]u8
		leaf := leaf_c(names[kind], &buffer)
		before, named := verify_install_node(parent, leaf, dir.fd, DIR_MODE | 0o700, device)
		if !named || !stage_metadata_matches(before, tree.creation.nodes[stage_directory_index(kind)]) do return .Identity
		after, changed := chmod_install_node(parent, leaf, dir.fd, before, DIR_MODE | 0o755)
		if changed != .None do return changed
		if !install_sync(dir.fd) do return .IO
		last, current := verify_install_node(parent, leaf, dir.fd, DIR_MODE | 0o755, device)
		if !current || !same_node(after, last) do return .Identity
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
		parent := tree.dirs[dir].fd
		leaf := member_leaf(m.name, &buffer)
		s, exists, err := named_install(parent, leaf)
		if err != .None || !exists do return .Identity
		mode := mode_of(s)
		if mode != FILE_MODE | 0o600 && mode != FILE_MODE | m.mode do return .Identity
		err = remove_owned(parent, leaf, mode, tree.creation.nodes[i+1], &tree.cleanup)
		if err != .None do return err
	}
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	#reverse for _, dir in tree.dirs {
		if tree.made[dir] == {} do continue
		old := box.fd if dir == .App else tree.dirs[parents[dir]].fd
		buffer: [256]u8
		leaf := leaf_c(names[dir], &buffer)
		s, exists, err := named_install(old, leaf)
		if err != .None || !exists do return .Identity
		mode := mode_of(s)
		if mode != DIR_MODE | 0o700 && mode != DIR_MODE | 0o755 do return .Identity
		err = remove_owned(old, leaf, mode, tree.creation.nodes[stage_directory_index(dir)], &tree.cleanup)
		if err != .None do return err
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

@(private)
stage_outcome :: proc(id: dd.ID, err, cleanup: dd.Error, moved, evidence_attempted: bool) -> dd.Outcome {
	outcome := operation_outcome(id, err, cleanup, moved)
	if err == .Identity || (!moved && evidence_attempted) {
		outcome.decision, outcome.publication, outcome.transaction = .Recovery_Required, .Recovery_Required, id
		outcome.remaining = {.Candidate}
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
	err := preflight_build_images(workspace, source.fd, &build, context.allocator)
	if err == .None && cancelled(workspace) do err = .Cancelled
	if err == .None && !node_still_named(parent, source_leaf, source, true) do err = .Stale
	if err != .None do return {}, stage_outcome(id, err, .None, false, false)
	pending_name, final_name: [64]u8
	pending := pin_name(".stage-", id, &pending_name)
	final := pin_name("stage-", id, &final_name)
	box_id: dd.Root_ID
	box, created := create_dir(parent, pending, &box_id)
	if created != .None do return {}, operation_outcome(id, created, .None, false)
	tree: Bundle_Files
	bundle := dd.Bundle{build_digest = build_pin.digest, version = build.version, build_number = build.build_number}
	err = populate_stage(workspace, box, source, &build, icon, &bundle, &tree)
	if err == .None && !node_still_named(parent, source_leaf, source, true) do err = .Stale
	closed := close_bundle_dirs(&tree, box.fd, dd.BUNDLE_NAME, false)
	cleanup := tree.cleanup
	if closed == .Identity {
		err = first_error(err, closed)
	} else {
		cleanup = first_error(cleanup, closed)
	}
	device := identity(box.stat).device
	if err == .None && cleanup == .None do err = verify_stage_tree(box.fd, dd.BUNDLE_NAME, device, &tree.creation, &cleanup)
	if err == .None && cleanup == .None do _, err = inspect_tree(box.fd, dd.BUNDLE_NAME, &bundle)
	if err == .None && cleanup == .None do err, cleanup = probe_bundle(workspace, box.fd, id, bundle.version)
	if err == .None && cleanup == .None do _, err = inspect_tree(box.fd, dd.BUNDLE_NAME, &bundle)
	if err == .None && cleanup == .None do err = verify_stage_tree(box.fd, dd.BUNDLE_NAME, device, &tree.creation, &cleanup)
	if err == .None && !node_still_named(parent, source_leaf, source, true) do err = .Stale

	manifest_id: dd.Root_ID
	pin := dd.Bundle_Pin{generation = id}
	if err == .None && cleanup == .None do pin.digest, err = seal_stage(box.fd, id, &bundle, &manifest_id)
	if err == .None && cleanup == .None {
		if _, _, refreshed := workspace_descriptor(workspace); refreshed != .None do err = .Recovery_Required
	}
	if err == .None && cancelled(workspace) do err = .Cancelled
	evidence_attempted := err == .None && cleanup == .None
	if evidence_attempted do err = stage_seal_metadata(workspace, box.fd, dd.BUNDLE_NAME, pin, tree.creation, &cleanup)
	moved := false
	if err == .None && cleanup == .None do moved, err = publish_generation(parent, pending, final, box)
	if moved && err == .None {
		if !node_still_named(parent, final, box, false) {
			err = .Identity
		} else {
			err = verify_stage_tree(box.fd, dd.BUNDLE_NAME, device, &tree.creation, &cleanup)
		}
	}
	can_clean := !moved && !evidence_attempted && err != .Recovery_Required && err != .Identity
	if can_clean && cleanup == .None {
		// Reopen only the same captured directory identities for partial cleanup.
		cleanup = cleanup_stage_dirs(box, &tree, manifest_id)
		cleanup = first_error(cleanup, tree.cleanup)
	}
	cleanup = first_error(cleanup, close_fd(box.fd))
	if can_clean && cleanup == .None {
		cleanup = remove_known(parent, pending, DIR_MODE, box_id)
	}
	outcome := stage_outcome(id, err, cleanup, moved, evidence_attempted)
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
