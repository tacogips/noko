#+build darwin
package deliverylocal

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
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

// Fixed-value inventory. The backing witness is internal to this unit and is created by inspection
// or, for Release_Baseline, by decoding against independent roots and pins.
Build_Baseline :: struct {
	_build: dd.Build_Pin,
	_box, _record: Release_Source_Node_Witness,
	_images: [dd.Role]Release_Source_Node_Witness,
}

Release_Baseline :: struct {
	_witness: Release_Source_Continuity,
}

Release_Baseline_Roots :: [4]Release_Source_Root // workspace, metadata owner, source, toolchain

// Compare only the custody witness of two successful reads. Callers still
// compare the independently admitted description and actual file bytes.
release_source_same_continuity :: proc(first, next: ^Release_Source) -> bool {
	if first == nil || next == nil do return false
	return release_source_has_witness(first) && release_source_has_witness(next) &&
	       release_same_witness(&first._continuity, &next._continuity)
}

@(private = "file")
release_source_has_witness :: proc(source: ^Release_Source) -> bool {
	return source != nil && source.build == source._continuity.build && source.bundle == source._continuity.bundle
}

@(private = "file")
release_same_witness :: proc(a, b: ^Release_Source_Continuity) -> bool {
	return a.build != {} && a.bundle != {} && a.evidence_bytes != {} && a^ == b^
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
	return release_custody_impl(workspace, store, e, cleanup, nil, nil, false, custody_flock_attempt, custody_probe_close)
}

@(private)
release_custody_impl :: proc(workspace: ^Workspace, store: ^Directory, e: ^Release_Source_Expected,
                             cleanup: ^dd.Error, io: ^Read_IO_Check, data: rawptr, $checked: bool,
                             $attempt: proc(rawptr, posix.FD) -> (bool, posix.Errno),
                             $release: proc(posix.FD) -> dd.Error) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		if workspace == nil || store == nil || e == nil do return read_io_primary(io, checked, .Identity)
	}
	if workspace.metadata_store != store do return read_io_primary(io, checked, .Identity)
	if !release_root_current_impl(&workspace.directory, e.workspace, io, checked) ||
	   !release_root_current_impl(store, e.metadata_owner, io, checked) {
		when checked do return read_io_primary(io, checked)
		return .Identity
	}
	if store.id == workspace.directory.id || store.id.device != workspace.directory.id.device {
		return read_io_primary(io, checked, .Identity)
	}
	if !pin_named_path_impl(e.source.path, e.source.id, io, checked) ||
	   !pin_named_path_impl(e.toolchain.path, e.toolchain.id, io, checked) {
		when checked do return read_io_primary(io, checked)
		return .Identity
	}
	// An independent open description must contend with the run owner's
	// lease. The trusted request callback identifies who owns that lease.
	if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	fd := posix.openat(store.fd, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 do return read_io_primary(io, checked, .IO)
	err: dd.Error
	if read_io_tick(io, checked, 0) {
		err = custody_flock(fd, io, data, checked, true, attempt)
	} else {
		err = read_io_primary(io, checked)
	}
	closed := release(fd)
	when checked {
		read_io_cleanup(io, checked, closed)
	} else {
		if closed != .None do cleanup^ = closed
	}
	return read_io_primary(io, checked, err)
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
                                  roots: Release_Baseline_Roots, build: dd.Build_Pin, bundle: dd.Bundle_Pin,
                                  creation: ^Stage_Creation, evidence: ^[STAGE_METADATA_SIZE]u8) {
	for root, i in roots {
		w.roots[i].id = root.id
		copy(w.roots[i].path[:], root.path)
	}
	w.build, w.bundle = build, bundle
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
		if part.kind == .Icon && observed[i].digest != e.icon do return .Icon
		if err = release_member_content(part.kind, bytes, bundle); err != .None do return err
	}
	if observed != bundle.members do return .Pin
	out.description.members = observed
	out.description.tree_digest = tree_digest(&out.description)
	if out.description.tree_digest != bundle.tree_digest ||
	   out.description.tree_digest != e.tree {return .Pin}
	return .None
}

@(private = "file")
release_member_content :: proc(kind: dd.Member_Kind, bytes: []u8, bundle: ^dd.Bundle) -> dd.Error {
	#partial switch kind {
	case .Plist:
		plist: [4096]u8
		if string(bytes) != render_plist(bundle.version, bundle.build_number, plist[:]) do return .Metadata
	case .Icon:
		if !valid_icon(bytes) do return .Icon
	}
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
	return release_nodes_current(r)
}

@(private = "file")
release_nodes_current :: proc(r: ^Release_Source_Read) -> dd.Error {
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
release_hold_build_record :: proc(r: ^Release_Source_Read, parent: posix.FD, name: cstring, device: u64,
                                  allocator: mem.Allocator) -> ([]u8, dd.Error) {
	if err := release_open_node(&r.build_box, parent, name, DIR_MODE | 0o700, device, &r.cleanup); err != .None do return nil, err
	build_names := RELEASE_BUILD_NAMES
	if err := release_exact_names(r.build_box.fd, build_names[:], &r.cleanup); err != .None || r.cleanup != .None do return nil, err
	if err := release_open_node(&r.build_record, r.build_box.fd, BUILD_RECORD, FILE_MODE | 0o600, device, &r.cleanup); err != .None do return nil, err
	return release_read(&r.build_record, dd.MAX_RECORD_BYTES, allocator)
}

@(private = "file")
release_hold_evidence :: proc(r: ^Release_Source_Read, store: ^Directory, name: cstring, workspace: dd.Root_ID,
                              pin: dd.Bundle_Pin, evidence: ^[STAGE_METADATA_SIZE]u8) -> (Stage_Creation, dd.Error) {
	err := release_open_node(&r.evidence, store.fd, name, FILE_MODE | 0o400, workspace.device, &r.cleanup)
	if err != .None do return {}, err
	if r.evidence.node.stat.st_size != len(evidence) do return {}, .Identity
	if err = read_exact(r.evidence.fd, evidence[:], 0); err != .None do return {}, err
	if !release_node_current(&r.evidence) do return {}, .Identity
	return release_decode_evidence(evidence[:], workspace, pin)
}

@(private = "file")
release_read_locked :: proc(workspace: ^Workspace, store: ^Directory, e: ^Release_Source_Expected,
                             lease: Release_Source_Lease, r: ^Release_Source_Read, out: ^Release_Source,
                             build_name, stage_name, evidence_name: cstring) -> dd.Error {
	if err := lease.current(lease.data); err != .None do return err
	if err := release_custody(workspace, store, e, &r.cleanup); err != .None || r.cleanup != .None do return err
	device, parent := e.workspace.id.device, workspace.directory.fd
	build_bytes, err := release_hold_build_record(r, parent, build_name, device, out.allocator)
	if err != .None || r.cleanup != .None do return err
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

	evidence: [STAGE_METADATA_SIZE]u8
	creation, parsed := release_hold_evidence(r, store, evidence_name, e.workspace.id, e.bundle, &evidence)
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
	roots := Release_Baseline_Roots{e.workspace, e.metadata_owner, e.source, e.toolchain}
	release_capture_continuity(&out._continuity, r, roots, e.build, e.bundle, &creation, &evidence)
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
	result := release_finish_read(&r, lock, err)
	if err != .None || r.cleanup != .None {
		release_source_destroy(&out)
		return {}, result
	}
	out.build, out.bundle, out.target = request.build, request.bundle, RELEASE_SOURCE_TARGET
	return out, result
}

@(private = "file")
baseline_build_snapshot :: proc(r: ^Release_Source_Read, pin: dd.Build_Pin) -> Build_Baseline {
	out := Build_Baseline{_build = pin, _box = release_witness_node(r.build_box.node),
	                     _record = release_witness_node(r.build_record.node)}
	for role in dd.Role do out._images[role] = release_witness_node(r.images[role].node)
	return out
}

// Holds the build nodes for the caller's final comparison. The returned
// record borrows the bytes supplied by the caller.
@(private = "file")
baseline_read_build :: proc(r: ^Release_Source_Read, d: ^Directory, pin: dd.Build_Pin,
                            bytes: ^[]u8, allocator: mem.Allocator) -> (dd.Build, dd.Error) {
	buffer: [64]u8
	name := pin_name("build-", pin.generation, &buffer)
	err: dd.Error
	bytes^, err = release_hold_build_record(r, d.fd, name, d.id.device, allocator)
	if err != .None || r.cleanup != .None do return {}, err
	build, parsed := parse_build_record(bytes^, pin)
	if parsed != .None do return {}, parsed
	for part in install_layout {
		if part.kind != .Executable do continue
		image := &r.images[part.role]
		if err = release_open_node(image, r.build_box.fd, part.name, part.mode, d.id.device, &r.cleanup);
		   err != .None do return {}, err
		body, read := release_read(image, int(build.members[part.role].length), allocator)
		if read != .None do return {}, read
		defer delete(body, allocator)
		if u64(len(body)) != build.members[part.role].length || hash_bytes(body) != build.members[part.role].digest {
			return {}, .Pin
		}
		if !valid_image(body) do return {}, .Image
	}
	return build, .None
}

@(private = "file")
baseline_build_current :: proc(r: ^Release_Source_Read, bytes: []u8) -> dd.Error {
	names := RELEASE_BUILD_NAMES
	if err := release_exact_names(r.build_box.fd, names[:], &r.cleanup); err != .None || r.cleanup != .None do return err
	if err := release_reopen(&r.build_record, bytes, &r.cleanup); err != .None || r.cleanup != .None do return err
	if !release_node_current(&r.build_box) do return .Identity
	for &image in r.images {
		if !release_node_current(&image) do return .Identity
	}
	return .None
}

@(private = "file")
release_finish_read :: proc(r: ^Release_Source_Read, lock: posix.FD, err: dd.Error) -> dd.Outcome {
	release_close_read(r)
	if posix.close(lock) != .OK do r.cleanup = .IO
	result := refusal(err)
	result.cleanup = r.cleanup
	if r.cleanup != .None do result.decision, result.publication = .Recovery_Required, .Recovery_Required
	return result
}

// Observe the published build under the workspace work lock. The launcher
// retains the workspace and excludes writers between producer and inventory.
inspect_build_baseline :: proc(workspace: ^Workspace, pin: dd.Build_Pin,
                               allocator: mem.Allocator) -> (Build_Baseline, dd.Outcome) {
	if workspace == nil do return {}, refusal(.Authority)
	if pin.generation == {} || pin.digest == {} {return {}, refusal(.Pin)}
	if allocator.procedure == nil do return {}, refusal(.Allocation)
	lock, locked := work_lock(workspace)
	if locked != .None do return {}, refusal(locked)
	r: Release_Source_Read
	bytes: []u8
	_, err := baseline_read_build(&r, &workspace.directory, pin, &bytes, allocator)
	defer if bytes != nil do delete(bytes, allocator)
	if err == .None && r.cleanup == .None {
		err = baseline_build_current(&r, bytes)
		if err == .None && !directory_current(&workspace.directory) do err = .Identity
	}
	out := baseline_build_snapshot(&r, pin)
	result := release_finish_read(&r, lock, err)
	if result.primary != .None || result.cleanup != .None do return {}, result
	return out, result
}

@(private = "file")
baseline_roots_current :: proc(workspace: ^Workspace, store: ^Directory, roots: Release_Baseline_Roots) -> bool {
	return workspace.metadata_store == store && release_root_current(&workspace.directory, roots[0]) &&
	       release_root_current(store, roots[1]) && pin_named_path(roots[2].path, roots[2].id) &&
	       pin_named_path(roots[3].path, roots[3].id)
}

// Verify the pinned stage against held nodes and the independent build read.
@(private = "file")
baseline_read_stage :: proc(r: ^Release_Source_Read, d, store: ^Directory, build: ^dd.Build,
                            build_pin: dd.Build_Pin, pin: dd.Bundle_Pin, allocator: mem.Allocator,
                            evidence: ^[STAGE_METADATA_SIZE]u8, creation: ^Stage_Creation) -> dd.Error {
	stage_buf, evidence_buf: [64]u8
	stage := pin_name("stage-", pin.generation, &stage_buf)
	sealed := pin_name("stage-metadata-", pin.generation, &evidence_buf)
	device := d.id.device
	err: dd.Error
	creation^, err = release_hold_evidence(r, store, sealed, d.id, pin, evidence)
	if err != .None do return err
	if err = release_open_node(&r.stage_box, d.fd, stage, DIR_MODE | 0o700, device, &r.cleanup); err != .None do return err
	if err = release_box_names(r); err != .None || r.cleanup != .None do return err
	if err = release_open_node(&r.bundle_record, r.stage_box.fd, BUNDLE_RECORD, FILE_MODE | 0o600, device, &r.cleanup);
	   err != .None do return err
	manifest, read := release_read(&r.bundle_record, dd.MAX_RECORD_BYTES, allocator)
	if read != .None do return read
	defer delete(manifest, allocator)
	bundle, parsed := parse_bundle_record(manifest, pin)
	if parsed != .None do return parsed
	if bundle.build_digest != build_pin.digest || bundle.version != build.version ||
	   bundle.build_number != build.build_number {return .Pin}
	err = release_open_node(&r.app[0], r.stage_box.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, device, &r.cleanup)
	if err != .None do return err
	if metadata_pin(r.app[0].node) != creation.nodes[0] do return .Identity
	for part, i in install_layout {
		parent := r.app[part.parent+1].fd
		node := &r.app[i+1]
		if err = release_open_node(node, parent, part.name, part.mode, device, &r.cleanup); err != .None do return err
		if metadata_pin(node.node) != creation.nodes[i+1] do return .Identity
		member := bundle.members[i]
		if part.kind == .Executable {
			built := build.members[part.role]
			if member.length != built.length || member.digest != built.digest do return .Pin
		}
		if part.kind == .Directory do continue
		body, status := release_read(node, int(member_limit(i)), allocator)
		if status != .None do return status
		defer delete(body, allocator)
		if u64(len(body)) != member.length || hash_bytes(body) != member.digest do return .Pin
		if err = release_member_content(part.kind, body, &bundle); err != .None do return err
	}
	if err = release_reopen(&r.bundle_record, manifest, &r.cleanup); err != .None || r.cleanup != .None do return err
	if err = release_reopen(&r.evidence, evidence[:], &r.cleanup); err != .None || r.cleanup != .None do return err
	return verify_stage_tree(r.stage_box.fd, dd.BUNDLE_NAME, device, creation, &r.cleanup)
}

// The launcher retains the bound metadata owner and its exclusive custody.
// Observe the stage independently, with no release request or lease callback.
inspect_release_baseline :: proc(workspace: ^Workspace, roots: Release_Baseline_Roots,
                                 first: ^Build_Baseline, pin: dd.Bundle_Pin,
                                 allocator: mem.Allocator) -> (Release_Baseline, dd.Outcome) {
	if workspace == nil || workspace.metadata_store == nil do return {}, refusal(.Authority)
	if first == nil || first._build.generation == {} || first._build.digest == {} ||
	   pin.generation == {} || pin.digest == {} {return {}, refusal(.Pin)}
	if allocator.procedure == nil do return {}, refusal(.Allocation)
	if !baseline_roots_valid(roots) do return {}, refusal(.Identity)
	lock, locked := work_lock(workspace)
	if locked != .None do return {}, refusal(locked)
	r: Release_Source_Read
	out: Release_Baseline
	store := workspace.metadata_store
	err := dd.Error.Identity
	if baseline_roots_current(workspace, store, roots) {
		bytes: []u8
		build, read := baseline_read_build(&r, &workspace.directory, first._build, &bytes, allocator)
		defer if bytes != nil do delete(bytes, allocator)
		err = read
		if err == .None && r.cleanup == .None {
			evidence: [STAGE_METADATA_SIZE]u8
			creation: Stage_Creation
			err = .Identity
			if baseline_build_snapshot(&r, first._build) == first^ {
				err = baseline_read_stage(&r, &workspace.directory, store, &build, first._build, pin, allocator, &evidence, &creation)
			}
			if err == .None && r.cleanup == .None do err = baseline_build_current(&r, bytes)
			if err == .None && r.cleanup == .None do err = release_box_names(&r)
			if err == .None && r.cleanup == .None do err = release_nodes_current(&r)
			if err == .None && r.cleanup == .None {
				release_capture_continuity(&out._witness, &r, roots, first._build, pin, &creation, &evidence)
				if !baseline_roots_current(workspace, store, roots) || !baseline_valid(&out._witness) do err = .Identity
			}
		}
	}
	result := release_finish_read(&r, lock, err)
	if result.primary != .None || result.cleanup != .None do return {}, result
	return out, result
}

@(private = "file")
baseline_id_valid :: proc(id: dd.Root_ID) -> bool {
	return 0 < id.device && id.device <= u64(max(u32)) && id.inode != 0
}

@(private = "file")
baseline_roots_valid :: proc(roots: Release_Baseline_Roots) -> bool {
	for root, i in roots {
		if !baseline_id_valid(root.id) || !valid_absolute(root.path) || !utf8.valid_string(root.path) do return false
		for j in 0..<i {
			if roots[j].id == root.id || roots[j].path == root.path do return false
		}
	}
	return roots[0].id.device == roots[1].id.device &&
	       !(strings.has_prefix(roots[1].path, roots[0].path) && roots[1].path[len(roots[0].path)] == '/') &&
	       disjoint(roots[0].path, roots[2].path) && disjoint(roots[0].path, roots[3].path) &&
	       disjoint(roots[2].path, roots[3].path)
}

@(private = "file")
baseline_node_valid :: proc(n: Release_Source_Node_Witness, device: u64, mode: u16, cap := 0) -> bool {
	if !baseline_id_valid(n.id) || n.id.device != device || n.mode != mode || n.flags != 0 ||
	   n.links == 0 || n.links > u64(max(u16)) || n.size < 0 || !valid_stamp(n.stamp, true) {return false}
	for ts in ([?][2]i64{n.modified, n.changed, n.born}) {
		if ts[1] < 0 || ts[1] >= 1_000_000_000 do return false
	}
	return cap == 0 || (n.links == 1 && 0 < n.size && n.size <= i64(cap))
}

@(private = "file")
baseline_valid :: proc(w: ^Release_Source_Continuity) -> bool {
	if w.build.generation == {} || w.build.digest == {} || w.bundle.generation == {} || w.bundle.digest == {} do return false
	roots: Release_Baseline_Roots
	for &root, i in w.roots {
		end := strings.index_byte(string(root.path[:]), 0)
		if end < 0 do end = len(root.path)
		for b in root.path[end:] {
			if b != 0 do return false
		}
		roots[i] = {root.id, string(root.path[:end])}
	}
	if !baseline_roots_valid(roots) do return false
	device := roots[0].id.device
	creation, err := release_decode_evidence(w.evidence_bytes[:], roots[0].id, w.bundle)
	if err != .None || creation != w.creation do return false
	if !baseline_node_valid(w.build_box, device, DIR_MODE | 0o700) ||
	   !baseline_node_valid(w.stage_box, device, DIR_MODE | 0o700) ||
	   !baseline_node_valid(w.build_record, device, FILE_MODE | 0o600, dd.MAX_RECORD_BYTES) ||
	   !baseline_node_valid(w.bundle_record, device, FILE_MODE | 0o600, dd.MAX_RECORD_BYTES) ||
	   !baseline_node_valid(w.evidence, device, FILE_MODE | 0o400, STAGE_METADATA_SIZE) ||
	   w.evidence.size != STAGE_METADATA_SIZE || !baseline_node_valid(w.app[0], device, DIR_MODE | 0o755) {return false}
	for image in w.images {
		if !baseline_node_valid(image, device, FILE_MODE | 0o755, dd.MAX_IMAGE_BYTES) do return false
	}
	for part, i in install_layout {
		node := w.app[i+1]
		if !baseline_node_valid(node, device, part.mode, int(member_limit(i))) ||
		   (part.kind == .Executable && node.size != w.images[part.role].size) {return false}
	}
	for node, i in w.app {
		if (Metadata_Pin{node.id, node.stamp}) != w.creation.nodes[i] do return false
	}
	nodes := [?]Release_Source_Node_Witness{
		w.build_box, w.stage_box, w.build_record, w.bundle_record, w.evidence,
		w.images[.App], w.images[.CLI], w.images[.Storage],
		w.app[0], w.app[1], w.app[2], w.app[3], w.app[4], w.app[5], w.app[6], w.app[7], w.app[8],
	}
	for node, i in nodes {
		if node.uid != w.build_box.uid do return false
		for root in roots {
			if node.id == root.id do return false
		}
		for j in 0..<i {
			if node.id == nodes[j].id do return false
		}
	}
	return true
}

baseline_equal :: proc(first, next: ^Release_Baseline) -> bool {
	return first != nil && next != nil && baseline_valid(&first._witness) &&
	       release_same_witness(&first._witness, &next._witness)
}

baseline_matches :: proc(baseline: ^Release_Baseline, source: ^Release_Source) -> bool {
	return baseline != nil && release_source_has_witness(source) && baseline_valid(&baseline._witness) &&
	       release_same_witness(&baseline._witness, &source._continuity)
}

// Darwin stat field widths underlying the fixed wire representation.
#assert(size_of(posix.dev_t) == 4 && size_of(posix.ino_t) == 8 && size_of(posix.mode_t) == 2)
#assert(size_of(posix.uid_t) == 4 && size_of(posix.gid_t) == 4 && size_of(posix.nlink_t) == 2)
#assert(size_of(posix.off_t) == 8 && size_of(int) == 8)
#assert(size_of(posix.timespec{}.tv_sec) == 8 && size_of(posix.timespec{}.tv_nsec) == 8)
#assert(size_of(posix.stat_t{}.st_flags) == 4 && size_of(posix.stat_t{}.st_gen) == 4)
#assert(PATH_CAP == 1024 && STAGE_METADATA_SIZE == 558 && len(dd.Role) == 3 && dd.BUNDLE_MEMBER_COUNT == 8)
RELEASE_BASELINE_SIZE :: 4*(16+PATH_CAP) + 2*48 + STAGE_METADATA_SIZE + 9*49 + 17*(98+33)
#assert(RELEASE_BASELINE_SIZE == 7482)

@(private = "file")
baseline_wire_node :: proc(w: ^Record_Wire, n: ^Release_Source_Node_Witness) {
	wire_id(w, &n.id)
	wire_int(w, &n.mode)
	wire_int(w, &n.uid)
	wire_int(w, &n.gid)
	wire_int(w, &n.size)
	wire_int(w, &n.links)
	for ts in ([?]^[2]i64{&n.modified, &n.changed, &n.born}) {
		for &word in ts^ do wire_int(w, &word)
	}
	wire_int(w, &n.flags)
	wire_int(w, &n.generation)
	wire_stamp(w, &n.stamp)
}

@(private = "file")
baseline_wire :: proc(w: ^Record_Wire, b: ^Release_Source_Continuity) {
	for &root in b.roots {
		wire_id(w, &root.id)
		wire_bytes(w, root.path[:])
	}
	wire_bytes(w, b.build.generation[:])
	wire_bytes(w, b.build.digest[:])
	wire_pin(w, &b.bundle)
	wire_bytes(w, b.evidence_bytes[:])
	for &node in b.creation.nodes {
		wire_id(w, &node.id)
		wire_stamp(w, &node.stamp)
	}
	for node in ([?]^Release_Source_Node_Witness{&b.build_box, &b.stage_box, &b.build_record, &b.bundle_record, &b.evidence}) {
		baseline_wire_node(w, node)
	}
	for &node in b.images do baseline_wire_node(w, &node)
	for &node in b.app do baseline_wire_node(w, &node)
}

// Encode into caller storage. A larger buffer is allowed and its tail is untouched.
baseline_encode :: proc(bytes: []u8, baseline: ^Release_Baseline) -> (int, dd.Error) {
	if len(bytes) < RELEASE_BASELINE_SIZE do return 0, .Bounds
	if baseline == nil || !baseline_valid(&baseline._witness) do return 0, .Record
	wire := Record_Wire{data = bytes[:RELEASE_BASELINE_SIZE], ok = true}
	baseline_wire(&wire, &baseline._witness)
	if !wire.ok || wire.offset != RELEASE_BASELINE_SIZE do return 0, .Record
	return wire.offset, .None
}

// Decode a passive value against independently supplied roots and pins.
baseline_decode :: proc(bytes: []u8, roots: Release_Baseline_Roots, build: dd.Build_Pin,
                        bundle: dd.Bundle_Pin) -> (Release_Baseline, dd.Error) {
	if len(bytes) != RELEASE_BASELINE_SIZE do return {}, .Bounds
	if !baseline_roots_valid(roots) do return {}, .Identity
	out: Release_Baseline
	w := &out._witness
	wire := Record_Wire{data = bytes, ok = true, reading = true}
	baseline_wire(&wire, w)
	if !wire.ok || wire.offset != len(bytes) do return {}, .Record
	if w.build != build || w.bundle != bundle do return {}, .Pin
	for root, i in roots {
		expected := Release_Source_Root_Witness{id = root.id}
		copy(expected.path[:], root.path)
		if w.roots[i] != expected do return {}, .Identity
	}
	if !baseline_valid(w) do return {}, .Record
	return out, .None
}
