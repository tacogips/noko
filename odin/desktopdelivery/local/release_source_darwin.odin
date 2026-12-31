#+build darwin
package deliverylocal

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import dd ".."

RELEASE_SOURCE_TARGET :: "darwin-arm64"
RELEASE_SOURCE_DEPENDENCY_COUNT :: len(DEPENDENCIES)

Release_Source_Root :: struct {
	id: dd.Root_ID,
	path: string, // Canonical absolute path, independently observed by the launcher.
}

// All strings and vectors borrow the independent request for the call. Source
// and toolchain are the pinned export and prepared toolchain the launcher keeps
// live. Their digests and the component digests come from the reviewed export.
Release_Source_Expected :: struct {
	workspace, metadata_owner, source, toolchain: Release_Source_Root,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	tree, icon: dd.Digest,
	source_digest, toolchain_digest: dd.Digest,
	version, revision, soko_revision, target: string,
	build_number, minimum_build_number: u64,
	dependencies: [RELEASE_SOURCE_DEPENDENCY_COUNT]dd.Dependency,
	arguments: [dd.Role][]string,
}

// The trusted caller checks its already consumed request, lease ownership,
// cancellation and deadline synchronously at admission and revalidation.
Release_Source_Lease :: struct {
	data: rawptr,
	current: proc(data: rawptr) -> dd.Error,
}

// Move by clearing the original. Version and the five regular files belong to
// this owner. Directory file slots are nil. Members use Darwin layout order.
Release_Source :: struct {
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	description: dd.Bundle,
	target: string,
	revision: [40]u8,
	files: [dd.BUNDLE_MEMBER_COUNT][]u8,
	allocator: mem.Allocator,
	_continuity: Release_Source_Continuity,
}

@(private = "file")
Release_Source_Root_Witness :: struct {
	id: dd.Root_ID,
	path: [PATH_CAP]u8,
}

@(private = "file")
Release_Source_Node_Witness :: struct {
	id: dd.Root_ID,
	mode: u16,
	uid, gid, flags, generation: u32,
	links: u64,
	size: i64,
	modified, changed, born: [2]i64,
	stamp: Metadata_Stamp,
}

@(private = "file")
Release_Source_Continuity :: struct {
	roots: [4]Release_Source_Root_Witness,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	evidence_bytes: [STAGE_METADATA_SIZE]u8,
	creation: Stage_Creation,
	build_box, stage_box, build_record, bundle_record, evidence: Release_Source_Node_Witness,
	images: [dd.Role]Release_Source_Node_Witness,
	app: [dd.BUNDLE_MEMBER_COUNT+1]Release_Source_Node_Witness,
}

// Compare only the custody witness of two successful reads. Callers still
// compare the independently admitted description and actual file bytes.
release_source_same_continuity :: proc(first, next: ^Release_Source) -> bool {
	if first == nil || next == nil do return false
	a, b := &first._continuity, &next._continuity
	if a.build == {} || a.bundle == {} ||
	   a.build != first.build || b.build != next.build ||
	   a.bundle != first.bundle || b.bundle != next.bundle ||
	   a.build != b.build || a.bundle != b.bundle || a.roots != b.roots ||
	   a.evidence_bytes == {} || a.evidence_bytes != b.evidence_bytes || a.creation != b.creation {
		return false
	}
	return a.build_box == b.build_box && a.stage_box == b.stage_box &&
	       a.build_record == b.build_record && a.bundle_record == b.bundle_record &&
	       a.evidence == b.evidence && a.images == b.images && a.app == b.app
}

release_source_destroy :: proc(source: ^Release_Source) {
	if source == nil do return
	if source.description.version != "" do delete(source.description.version, source.allocator)
	for bytes in source.files {
		if bytes != nil do delete(bytes, source.allocator)
	}
	source^ = {}
}

// Also used on signed executables. This is strictly the stage image predicate.
release_valid_image :: proc(bytes: []u8) -> bool {
	return valid_image(bytes)
}

@(private = "file")
Release_Build_Record :: struct {
	build: dd.Build,
	dependencies: [RELEASE_SOURCE_DEPENDENCY_COUNT]dd.Dependency,
	words: [dd.Role][MAX_ARGS]string,
	counts: [dd.Role]int,
}

// Actual fields borrow bytes. The fixed arrays own their slots, without
// returning slices into a local array or changing the stage parser.
@(private = "file")
decode_release_build :: proc(bytes: []u8, pin: dd.Build_Pin) -> (Release_Build_Record, dd.Error) {
	structural, err := parse_build_record(bytes, pin)
	if err != .None do return {}, err
	r := Record_Reader{left = bytes}
	generation := pin.generation
	if get_text(&r, 32) != BUILD_FORMAT ||
	   string(take(&r, len(generation))) != string(generation[:]) {return {}, .Record}
	out: Release_Build_Record
	b := &out.build
	b.version = get_text(&r, dd.MAX_VERSION_BYTES)
	b.build_number = get_u64(&r)
	b.revision = get_text(&r, 40)
	b.source, b.compiler = get_digest(&r), get_digest(&r)
	mode := get_u32(&r)
	b.target = get_text(&r, 32)
	if b.version != structural.version || b.build_number != structural.build_number ||
	   b.revision != structural.revision || b.source != structural.source ||
	   b.compiler != structural.compiler || mode != u32(structural.mode) ||
	   b.target != structural.target || get_u32(&r) != RELEASE_SOURCE_DEPENDENCY_COUNT {
		return {}, .Record
	}
	b.mode = dd.Build_Mode(mode)
	for expected, i in DEPENDENCIES {
		name := get_text(&r, 32)
		digest := get_digest(&r)
		if name != expected || digest == {} do return {}, .Record
		out.dependencies[i] = {name, digest}
	}
	role_leaves := ROLE_LEAF
	for role in dd.Role {
		count := int(get_u32(&r))
		check := r
		if count <= 0 || count > MAX_ARGS ||
		   !read_build_arguments(&check, role, b.mode, b.version, role_leaves[role], count) {
			return {}, .Record
		}
		out.counts[role] = count
		output_index := count - (2 if role == .CLI else 1)
		for i in 0..<count {
			limit := PATH_CAP
			if i == output_index do limit = PATH_CAP+5
			if role == .CLI && i == count-1 do limit = dd.MAX_VERSION_BYTES+24
			out.words[role][i] = get_text(&r, limit)
		}
		if r.failed || len(r.left) != len(check.left) do return {}, .Record
		b.members[role] = get_member(&r)
		if b.members[role] != structural.members[role] do return {}, .Record
	}
	if r.failed || len(r.left) != 0 do return {}, .Record
	return out, .None
}

@(private = "file")
release_expected_valid :: proc(e: ^Release_Source_Expected) -> dd.Error {
	if e.build.generation == {} || e.build.digest == {} ||
	   e.bundle.generation == {} || e.bundle.digest == {} || e.tree == {} || e.icon == {} {return .Pin}
	if e.target != RELEASE_SOURCE_TARGET || !valid_revision(e.revision) ||
	   e.soko_revision != SOKO_BUILD_REVISION || e.source_digest == {} || e.toolchain_digest == {} ||
	   e.minimum_build_number == 0 {return .Authority}
	if version_core(e.version) == "" || e.build_number < e.minimum_build_number do return .Version
	for name, i in DEPENDENCIES {
		if e.dependencies[i].name != name || e.dependencies[i].identity == {} do return .Authority
	}
	for root in ([?]Release_Source_Root{e.workspace, e.metadata_owner, e.source, e.toolchain}) {
		if root.id.device == 0 || root.id.inode == 0 || !valid_absolute(root.path) do return .Authority
	}
	if !disjoint(e.workspace.path, e.source.path) || !disjoint(e.workspace.path, e.toolchain.path) ||
	   !disjoint(e.source.path, e.toolchain.path) || e.source.id == e.toolchain.id ||
	   e.source.id == e.workspace.id || e.toolchain.id == e.workspace.id {return .Identity}
	// Allow space in path components, and account for the final NUL.
	if len(e.workspace.path) + len("/stage-") + 2*len(dd.ID{}) + 1 + len(dd.BUNDLE_NAME) +
	   1 + INSTALL_LONGEST_MEMBER >= PATH_CAP ||
	   len(e.toolchain.path) + len("/odin") >= PATH_CAP {return .Bounds}
	return .None
}

@(private = "file")
release_match_build :: proc(actual: ^Release_Build_Record, e: ^Release_Source_Expected) -> dd.Error {
	b := &actual.build
	if b.mode != .Release || b.target != TARGET || b.version != e.version ||
	   b.build_number != e.build_number || b.revision != e.revision ||
	   b.source != e.source_digest || b.compiler != e.toolchain_digest ||
	   actual.dependencies != e.dependencies {return .Pin}

	compiler_buffer: [PATH_CAP]u8
	compiler := fmt.bprintf(compiler_buffer[:], "%s/odin", e.toolchain.path)
	generation: [64]u8
	pending := pin_name(".build-", e.build.generation, &generation)
	role_leaves := ROLE_LEAF
	for role in dd.Role {
		output_buffer: [PATH_CAP+5]u8
		output := fmt.bprintf(output_buffer[:], "-out:%s/%s/%s", e.workspace.path, string(pending), role_leaves[role])
		count := actual.counts[role]
		output_index := count - (2 if role == .CLI else 1)
		// The structural parser fixed all other words and their positions.
		if actual.words[role][0] != compiler || actual.words[role][output_index] != output ||
		   !slice.equal(actual.words[role][:count], e.arguments[role]) {return .Pin}
	}
	return .None
}

@(private = "file")
release_root_current :: proc(d: ^Directory, expected: Release_Source_Root) -> bool {
	return directory_current(d) && d.id == expected.id && string(d.path[:d.length]) == expected.path
}

@(private = "file")
release_custody :: proc(workspace: ^Workspace, store: ^Directory, e: ^Release_Source_Expected, cleanup: ^dd.Error) -> dd.Error {
	if workspace.metadata_store != store ||
	   !release_root_current(&workspace.directory, e.workspace) || !release_root_current(store, e.metadata_owner) ||
	   store.id == workspace.directory.id || store.id.device != workspace.directory.id.device ||
	   !pin_named_path(e.source.path, e.source.id) || !pin_named_path(e.toolchain.path, e.toolchain.id) {
		return .Identity
	}
	// An independent open description must contend with the run owner's
	// lease. The trusted request callback identifies who owns that lease.
	fd := posix.openat(store.fd, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 do return .IO
	err := dd.Error.Authority
	for {
		if delivery_flock(i32(fd), 2 | 4) == 0 do break
		why := posix.errno()
		if why == .EINTR do continue
		err = .None if why == .EWOULDBLOCK else .IO
		break
	}
	if posix.close(fd) != .OK do cleanup^ = .IO
	return err
}

@(private = "file")
Release_Source_Node :: struct {
	held: bool,
	parent, fd: posix.FD,
	leaf: [64]u8,
	mode: u16,
	node: Install_Node,
}

@(private = "file")
release_node_leaf :: proc(node: ^Release_Source_Node) -> cstring {
	return cstring(raw_data(node.leaf[:]))
}

@(private = "file")
release_open_node :: proc(out: ^Release_Source_Node, parent: posix.FD, leaf: cstring, mode: u16,
                          device: u64, cleanup: ^dd.Error) -> dd.Error {
	name := string(leaf)
	if len(name) == 0 || len(name) >= len(out.leaf) do return .Bounds
	before, found, err := named_install(parent, leaf)
	if err != .None do return err
	if !found || !private_install_stat(before, mode, device) do return .Identity
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if mode & TYPE_MASK == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, leaf, flags)
	if fd < 0 {
		why := posix.errno()
		return .Identity if why == .ENOENT || why == .ELOOP || why == .ENOTDIR else .IO
	}
	node, ok := verify_install_node(parent, leaf, fd, mode, device)
	if !ok || !stable(before, node.stat) {
		if posix.close(fd) != .OK do cleanup^ = .IO
		return .Identity
	}
	out^ = {held = true, parent = parent, fd = fd, mode = mode, node = node}
	copy(out.leaf[:], name)
	return .None
}

@(private = "file")
release_node_current :: proc(n: ^Release_Source_Node) -> bool {
	node, ok := verify_install_node(n.parent, release_node_leaf(n), n.fd, n.mode, identity(n.node.stat).device)
	return ok && same_node(node, n.node)
}

@(private = "file")
release_close_node :: proc(n: ^Release_Source_Node, cleanup: ^dd.Error) {
	if !n.held do return
	if posix.close(n.fd) != .OK do cleanup^ = .IO
	n^ = {}
}

@(private = "file")
release_read :: proc(n: ^Release_Source_Node, cap: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	bytes, err := read_node({n.fd, n.node.stat}, cap, allocator)
	if err != .None do return nil, err
	if len(bytes) != int(n.node.stat.st_size) {
		if bytes != nil do delete(bytes, allocator)
		return nil, .Allocation
	}
	if !release_node_current(n) {
		delete(bytes, allocator)
		return nil, .Identity
	}
	return bytes, .None
}

@(private = "file")
release_readback :: proc(node: ^Release_Source_Node, bytes: []u8) -> dd.Error {
	if node.node.stat.st_size != posix.off_t(len(bytes)) do return .Pin
	if err := readback(node.fd, bytes); err != .None do return err
	return .None if release_node_current(node) else .Identity
}

@(private = "file")
release_reopen :: proc(original: ^Release_Source_Node, bytes: []u8, cleanup: ^dd.Error) -> dd.Error {
	reopened: Release_Source_Node
	err := release_open_node(&reopened, original.parent, release_node_leaf(original), original.mode,
	                         identity(original.node.stat).device, cleanup)
	if err != .None do return err
	if !same_node(original.node, reopened.node) || !release_node_current(original) {
		err = .Identity
	} else {
		err = release_readback(&reopened, bytes)
	}
	release_close_node(&reopened, cleanup)
	return err
}

@(private = "file")
Release_Source_Read :: struct {
	build_box, stage_box, build_record, bundle_record, evidence: Release_Source_Node,
	images: [dd.Role]Release_Source_Node,
	app: [dd.BUNDLE_MEMBER_COUNT+1]Release_Source_Node,
	cleanup: dd.Error,
}

@(private = "file")
release_witness_node :: proc(node: Install_Node) -> Release_Source_Node_Witness {
	// Keep exactly the stat fields used by same_node and the metadata stamp.
	s := node.stat
	return {
		id = identity(s), mode = mode_of(s), uid = u32(s.st_uid), gid = u32(s.st_gid),
		flags = u32(s.st_flags), generation = u32(s.st_gen), links = u64(s.st_nlink), size = i64(s.st_size),
		modified = {i64(s.st_mtim.tv_sec), i64(s.st_mtim.tv_nsec)},
		changed = {i64(s.st_ctim.tv_sec), i64(s.st_ctim.tv_nsec)},
		born = {i64(s.st_birthtimespec.tv_sec), i64(s.st_birthtimespec.tv_nsec)},
		stamp = node.stamp,
	}
}

@(private = "file")
release_capture_continuity :: proc(w: ^Release_Source_Continuity, r: ^Release_Source_Read,
                                  e: ^Release_Source_Expected, creation: ^Stage_Creation,
                                  evidence: ^[STAGE_METADATA_SIZE]u8) {
	for root, i in ([?]Release_Source_Root{e.workspace, e.metadata_owner, e.source, e.toolchain}) {
		w.roots[i].id = root.id
		copy(w.roots[i].path[:], root.path)
	}
	w.build, w.bundle = e.build, e.bundle
	w.creation, w.evidence_bytes = creation^, evidence^
	w.build_box = release_witness_node(r.build_box.node)
	w.stage_box = release_witness_node(r.stage_box.node)
	w.build_record = release_witness_node(r.build_record.node)
	w.bundle_record = release_witness_node(r.bundle_record.node)
	w.evidence = release_witness_node(r.evidence.node)
	for role in dd.Role do w.images[role] = release_witness_node(r.images[role].node)
	for &node, i in r.app do w.app[i] = release_witness_node(node.node)
}

@(private = "file")
release_close_read :: proc(r: ^Release_Source_Read) {
	#reverse for &node in r.app do release_close_node(&node, &r.cleanup)
	for &node in r.images do release_close_node(&node, &r.cleanup)
	release_close_node(&r.evidence, &r.cleanup)
	release_close_node(&r.bundle_record, &r.cleanup)
	release_close_node(&r.build_record, &r.cleanup)
	release_close_node(&r.stage_box, &r.cleanup)
	release_close_node(&r.build_box, &r.cleanup)
}

@(private = "file")
release_exact_names :: proc(fd: posix.FD, names: []cstring, cleanup: ^dd.Error) -> dd.Error {
	mask, err := list_install(fd, names, cleanup)
	if err != .None do return err
	return .None if mask == member_bit(len(names)) - 1 else .Membership
}

@(private = "file")
RELEASE_BUILD_NAMES :: [?]cstring{BUILD_RECORD, "noko", "noko-app", "noko-storage"}
@(private = "file")
RELEASE_STAGE_NAMES :: [?]cstring{dd.BUNDLE_NAME, BUNDLE_RECORD}

@(private = "file")
release_box_names :: proc(r: ^Release_Source_Read) -> dd.Error {
	build_names, stage_names := RELEASE_BUILD_NAMES, RELEASE_STAGE_NAMES
	if err := release_exact_names(r.build_box.fd, build_names[:], &r.cleanup); err != .None || r.cleanup != .None do return err
	return release_exact_names(r.stage_box.fd, stage_names[:], &r.cleanup)
}

@(private = "file")
release_decode_evidence :: proc(bytes: []u8, workspace: dd.Root_ID, pin: dd.Bundle_Pin) -> (Stage_Creation, dd.Error) {
	if len(bytes) != STAGE_METADATA_SIZE do return {}, .Identity
	end :: STAGE_METADATA_SIZE - len(dd.Digest{})
	sum := record_digest(bytes[:end])
	if string(bytes[:len(STAGE_METADATA_MAGIC)]) != STAGE_METADATA_MAGIC ||
	   string(bytes[end:]) != string(sum[:]) {return {}, .Identity}
	wire := Record_Wire{data = bytes[len(STAGE_METADATA_MAGIC):end], reading = true, ok = true}
	id: dd.Root_ID
	pinned: dd.Bundle_Pin
	creation: Stage_Creation
	wire_stage_metadata(&wire, &id, &pinned, &creation)
	if !wire.ok || wire.offset != len(wire.data) || id != workspace || pinned != pin do return {}, .Identity
	return creation, .None
}

@(private = "file")
release_open_stage :: proc(workspace: ^Workspace, e: ^Release_Source_Expected,
                            r: ^Release_Source_Read, creation: ^Stage_Creation,
                            allocator: mem.Allocator) -> ([]u8, dd.Error) {
	fd, manifest, outcome := open_staged(workspace, e.bundle, allocator)
	r.cleanup = first_error(r.cleanup, outcome.cleanup)
	if outcome.primary != .None || r.cleanup != .None {
		if fd >= 0 && posix.close(fd) != .OK do r.cleanup = .IO
		if manifest != nil do delete(manifest, allocator)
		return nil, outcome.primary
	}
	held, ok := verify_install_node(r.stage_box.parent, release_node_leaf(&r.stage_box), fd, r.stage_box.mode, e.workspace.id.device)
	err := dd.Error.Identity
	if ok && same_node(held, r.stage_box.node) {
		err = release_readback(&r.bundle_record, manifest)
		if err == .None do err = verify_stage_tree(fd, dd.BUNDLE_NAME, e.workspace.id.device, creation, &r.cleanup)
	}
	if posix.close(fd) != .OK do r.cleanup = .IO
	if err != .None || r.cleanup != .None {
		delete(manifest, allocator)
		return nil, err
	}
	return manifest, .None
}

@(private = "file")
release_observe_app :: proc(r: ^Release_Source_Read, creation: ^Stage_Creation,
                             bundle: ^dd.Bundle, e: ^Release_Source_Expected, out: ^Release_Source) -> dd.Error {
	device := e.workspace.id.device
	err := release_open_node(&r.app[0], r.stage_box.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, device, &r.cleanup)
	if err != .None do return err
	if metadata_pin(r.app[0].node) != creation.nodes[0] do return .Identity
	observed := BUNDLE_LAYOUT
	for part, i in install_layout {
		node := &r.app[i+1]
		err = release_open_node(node, r.app[part.parent+1].fd, part.name, part.mode, device, &r.cleanup)
		if err != .None do return err
		if metadata_pin(node.node) != creation.nodes[i+1] do return .Identity
		observed[i].mode = mode_of(node.node.stat) & 0o777
		if part.kind == .Directory do continue
		bytes: []u8
		if part.kind == .Executable {
			bytes = out.files[i]
			// Compare the staged executable directly to the actual build file.
			if err = release_readback(node, bytes); err != .None do return err
		} else {
			bytes, err = release_read(node, int(member_limit(i)), out.allocator)
			if err != .None do return err
			out.files[i] = bytes
		}
		observed[i].length = u64(len(bytes))
		observed[i].digest = hash_bytes(bytes)
		switch part.kind {
		case .Plist:
			plist: [4096]u8
			if string(bytes) != render_plist(bundle.version, bundle.build_number, plist[:]) do return .Metadata
		case .Icon:
			if observed[i].digest != e.icon || !valid_icon(bytes) do return .Icon
		case .Executable, .Directory, .Invalid:
		}
	}
	if observed != bundle.members do return .Pin
	out.description.members = observed
	out.description.tree_digest = tree_digest(&out.description)
	if out.description.tree_digest != bundle.tree_digest ||
	   out.description.tree_digest != e.tree {return .Pin}
	return .None
}

@(private = "file")
release_revalidate :: proc(r: ^Release_Source_Read, e: ^Release_Source_Expected, creation: ^Stage_Creation,
                            build_bytes, manifest, evidence: []u8, out: ^Release_Source,
                            lease: Release_Source_Lease) -> dd.Error {
	if err := release_box_names(r); err != .None || r.cleanup != .None do return err
	if err := release_reopen(&r.build_record, build_bytes, &r.cleanup); err != .None || r.cleanup != .None do return err
	if err := release_reopen(&r.bundle_record, manifest, &r.cleanup); err != .None || r.cleanup != .None do return err

	// Reload the named evidence and verify both its bytes and every creation
	// pin before the final walk. Retain the initial descriptor until cleanup.
	node: Release_Source_Node
	err := release_open_node(&node, r.evidence.parent, release_node_leaf(&r.evidence), r.evidence.mode,
	                         e.workspace.id.device, &r.cleanup)
	if err != .None do return err
	reloaded: [STAGE_METADATA_SIZE]u8
	if !same_node(node.node, r.evidence.node) || !release_node_current(&r.evidence) ||
	   node.node.stat.st_size != len(reloaded) {
		err = .Identity
	} else {
		err = read_exact(node.fd, reloaded[:], 0)
		if err == .None {
			pins, parsed := release_decode_evidence(reloaded[:], e.workspace.id, e.bundle)
			if parsed != .None || pins != creation^ || !slice.equal(reloaded[:], evidence) ||
			   !release_node_current(&node) {err = .Identity}
		}
	}
	release_close_node(&node, &r.cleanup)
	if err != .None || r.cleanup != .None do return err

	for part, i in install_layout {
		if part.kind == .Directory do continue
		if err = release_reopen(&r.app[i+1], out.files[i], &r.cleanup); err != .None || r.cleanup != .None do return err
		if part.kind == .Executable {
			if err = release_reopen(&r.images[part.role], out.files[i], &r.cleanup); err != .None do return err
		}
		if r.cleanup != .None do return .None
	}
	err = verify_stage_tree(r.stage_box.fd, dd.BUNDLE_NAME, e.workspace.id.device, creation, &r.cleanup)
	if err != .None || r.cleanup != .None do return err
	if err = lease.current(lease.data); err != .None do return err
	for &held in r.app {
		if !release_node_current(&held) do return .Identity
	}
	if !release_node_current(&r.build_box) || !release_node_current(&r.stage_box) ||
	   !release_node_current(&r.build_record) || !release_node_current(&r.bundle_record) ||
	   !release_node_current(&r.evidence) {return .Identity}
	for &image in r.images {
		if !release_node_current(&image) do return .Identity
	}
	return .None
}

@(private = "file")
release_read_locked :: proc(workspace: ^Workspace, store: ^Directory, e: ^Release_Source_Expected,
                             lease: Release_Source_Lease, r: ^Release_Source_Read, out: ^Release_Source,
                             build_name, stage_name, evidence_name: cstring) -> dd.Error {
	if err := lease.current(lease.data); err != .None do return err
	if err := release_custody(workspace, store, e, &r.cleanup); err != .None || r.cleanup != .None do return err
	device, parent := e.workspace.id.device, workspace.directory.fd
	if err := release_open_node(&r.build_box, parent, build_name, DIR_MODE | 0o700, device, &r.cleanup); err != .None do return err
	build_names := RELEASE_BUILD_NAMES
	if err := release_exact_names(r.build_box.fd, build_names[:], &r.cleanup); err != .None || r.cleanup != .None do return err
	if err := release_open_node(&r.build_record, r.build_box.fd, BUILD_RECORD, FILE_MODE | 0o600, device, &r.cleanup); err != .None do return err
	build_bytes, err := release_read(&r.build_record, dd.MAX_RECORD_BYTES, out.allocator)
	if err != .None do return err
	defer delete(build_bytes, out.allocator)
	actual, decoded := decode_release_build(build_bytes, e.build)
	if decoded != .None do return decoded
	if err = release_match_build(&actual, e); err != .None do return err
	for part, i in install_layout {
		if part.kind != .Executable do continue
		image := &r.images[part.role]
		if err = release_open_node(image, r.build_box.fd, part.name, FILE_MODE | 0o755, device, &r.cleanup); err != .None do return err
		bytes, read := release_read(image, dd.MAX_IMAGE_BYTES, out.allocator)
		if read != .None do return read
		out.files[i] = bytes
		member := actual.build.members[part.role]
		if u64(len(bytes)) != member.length || hash_bytes(bytes) != member.digest do return .Pin
		if !valid_image(bytes) do return .Image
	}

	if err = release_open_node(&r.evidence, store.fd, evidence_name, FILE_MODE | 0o400, device, &r.cleanup); err != .None do return err
	evidence: [STAGE_METADATA_SIZE]u8
	if r.evidence.node.stat.st_size != len(evidence) do return .Identity
	if err = read_exact(r.evidence.fd, evidence[:], 0); err != .None do return err
	if !release_node_current(&r.evidence) do return .Identity
	creation, parsed := release_decode_evidence(evidence[:], e.workspace.id, e.bundle)
	if parsed != .None do return parsed

	if err = release_open_node(&r.stage_box, parent, stage_name, DIR_MODE | 0o700, device, &r.cleanup); err != .None do return err
	stage_names := RELEASE_STAGE_NAMES
	if err = release_exact_names(r.stage_box.fd, stage_names[:], &r.cleanup); err != .None || r.cleanup != .None do return err
	if err = release_open_node(&r.bundle_record, r.stage_box.fd, BUNDLE_RECORD, FILE_MODE | 0o600, device, &r.cleanup); err != .None do return err
	manifest, opened := release_open_stage(workspace, e, r, &creation, out.allocator)
	if opened != .None || r.cleanup != .None do return opened
	defer delete(manifest, out.allocator)
	bundle, parsed_bundle := parse_bundle_record(manifest, e.bundle)
	if parsed_bundle != .None do return parsed_bundle
	if bundle.build_digest != e.build.digest || bundle.version != actual.build.version ||
	   bundle.build_number != actual.build.build_number {return .Pin}
	if err = release_observe_app(r, &creation, &bundle, e, out); err != .None do return err

	// Finish acquiring owned memory before the last read so no allocation is
	// needed between revalidation and publishing the snapshot.
	out.description.version, err = clone_inspected_version(bundle.version, out.allocator)
	if err != .None do return err
	out.description.build_digest = bundle.build_digest
	out.description.build_number = bundle.build_number
	copy(out.revision[:], actual.build.revision)
	if err = lease.current(lease.data); err != .None do return err
	if err = release_revalidate(r, e, &creation, build_bytes, manifest, evidence[:], out, lease);
	   err != .None || r.cleanup != .None {return err}
	if err = release_custody(workspace, store, e, &r.cleanup); err != .None || r.cleanup != .None do return err
	release_capture_continuity(&out._continuity, r, e, &creation, &evidence)
	return .None
}

// Use a workspace and metadata owner opened with independently pinned launcher
// descriptors and bound by workspace_bind_stage_metadata. Keep both alive until
// after return, and close workspace before its metadata owner. The caller holds
// the exclusive run lease. This operation acquires and closes its own work lock.
// A snapshot is returned only if both outcome errors are .None.
read_release_source :: proc(workspace: ^Workspace, expected: Release_Source_Expected,
                            lease: Release_Source_Lease, allocator: mem.Allocator) -> (Release_Source, dd.Outcome) {
	if workspace == nil || workspace.metadata_store == nil || lease.current == nil do return {}, refusal(.Authority)
	if allocator.procedure == nil do return {}, refusal(.Allocation)
	request := expected
	if err := release_expected_valid(&request); err != .None do return {}, refusal(err)
	lock, locked := work_lock(workspace)
	if locked != .None do return {}, refusal(locked)

	context.allocator = allocator
	store := workspace.metadata_store
	out := Release_Source{allocator = allocator}
	r: Release_Source_Read
	// Names are copied into the locked read's fixed descriptor slots.
	build_buf, stage_buf, evidence_buf: [64]u8
	build_name := pin_name("build-", request.build.generation, &build_buf)
	stage_name := pin_name("stage-", request.bundle.generation, &stage_buf)
	evidence_name := pin_name("stage-metadata-", request.bundle.generation, &evidence_buf)
	err := release_read_locked(workspace, store, &request, lease, &r, &out, build_name, stage_name, evidence_name)
	release_close_read(&r)
	if posix.close(lock) != .OK do r.cleanup = .IO
	result := refusal(err)
	result.cleanup = r.cleanup
	if r.cleanup != .None {
		result.decision, result.publication = .Recovery_Required, .Recovery_Required
	}
	if err != .None || r.cleanup != .None {
		release_source_destroy(&out)
		return {}, result
	}
	out.build, out.bundle, out.target = request.build, request.bundle, RELEASE_SOURCE_TARGET
	return out, result
}
