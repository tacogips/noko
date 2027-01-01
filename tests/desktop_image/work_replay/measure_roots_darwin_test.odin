#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

foreign import measure_roots_libc "system:c"
@(default_calling_convention = "c")
foreign measure_roots_libc {
	@(private = "file", link_name = "flock")
	measure_roots_flock :: proc(fd, operation: i32) -> i32 ---
	@(private = "file", link_name = "acl_get_fd_np")
	measure_roots_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	measure_roots_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_free")
	measure_roots_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
Measure_Root_Node :: enum {
	Fixture, Store, Source, Tools, Release, Workspace,
	Version, Vendor, Emaki, Emaki_Input, Hako, Hako_Raven, Hako_Archive,
	HTTP, HTTP_Raven, TLS, TLS_Input, Soko, Soko_Input, Odin, Sentinel,
}

@(private = "file")
Measure_Root_Spec :: struct {
	parent: Measure_Root_Node,
	leaf: cstring,
	mode: u64,
}

@(private = "file")
MEASURE_ROOT_SPECS :: [Measure_Root_Node]Measure_Root_Spec{
	.Fixture = {},
	.Store = {.Fixture, "run owner", 0o40700},
	.Source = {.Fixture, "source export", 0o40700},
	.Tools = {.Fixture, "toolchain export", 0o40700},
	.Release = {.Fixture, "release parent", 0o40700},
	.Workspace = {.Store, "workspace", 0o40700},
	.Version = {.Source, "VERSION", 0o100644},
	.Vendor = {.Source, "vendor", 0o40755},
	.Emaki = {.Vendor, "emaki", 0o40755},
	.Emaki_Input = {.Emaki, "input", 0o100644},
	.Hako = {.Vendor, "hako", 0o40755},
	.Hako_Raven = {.Hako, ".raven", 0o40755},
	.Hako_Archive = {.Hako_Raven, "libhako_sqlite.a", 0o100644},
	.HTTP = {.Vendor, "odin-http-client", 0o40755},
	.HTTP_Raven = {.HTTP, ".raven", 0o40755},
	.TLS = {.HTTP_Raven, "tls", 0o40755},
	.TLS_Input = {.TLS, "input", 0o100644},
	.Soko = {.Vendor, "soko", 0o40755},
	.Soko_Input = {.Soko, "input", 0o100644},
	.Odin = {.Tools, "odin", 0o100644},
	.Sentinel = {.Release, "sentinel", 0o100600},
}

@(private = "file")
measure_root_spec :: proc(node: Measure_Root_Node) -> Measure_Root_Spec {
	specs := MEASURE_ROOT_SPECS
	return specs[node]
}

@(private = "file")
MEASURE_SOURCE_NODES :: [?]Measure_Root_Node{.Version, .Emaki_Input, .Hako_Archive, .TLS_Input, .Soko_Input}

@(private)
Measure_Root_Path :: struct {
	bytes: [1024]u8,
	length: int,
}

@(private)
Measure_Root_Handle :: struct {
	fd: posix.FD,
	owned: bool,
	path: Measure_Root_Path,
	id: dd.Root_ID,
	stamp: Retained_Stamp,
}

// Single owner. Initialize to zero, pass by pointer, and release with the
// original allocator. The fixture parent and seeds stay borrowed until release.
@(private)
Measure_Roots :: struct {
	nodes: [Measure_Root_Node]Measure_Root_Handle,
	seed_parent: Measure_Root_Handle,
	workspace_lock: Measure_Root_Handle,
	seeds: ^Measure_Seed,
	allocator: mem.Allocator,
	source_pin, tool_pin: dd.Digest,
	dependencies: [4]dd.Dependency,
	active, ready: bool,
	primary, recheck, cleanup: dd.Error,
}

@(private)
measure_root_route :: proc(path: ^Measure_Root_Path) -> string {
	return string(path.bytes[:path.length])
}

@(private)
measure_open_roots :: proc(parent: posix.FD, seeds: ^Measure_Seed, out: ^Measure_Roots,
	allocator: mem.Allocator,
) -> dd.Error {
	return measure_open_roots_with_pins(parent, seeds, out, allocator, MEASURE_SEED.slots)
}

@(private = "file")
measure_open_roots_with_pins :: proc(parent: posix.FD, seeds: ^Measure_Seed, out: ^Measure_Roots,
	allocator: mem.Allocator, pins: [5]Measure_File_Pin,
) -> dd.Error {
	if out == nil || out.active || seeds == nil || !seeds.active || !seeds.ready || allocator.procedure == nil {
		return .Invalid
	}
	building := Measure_Roots{active = true, allocator = allocator, seeds = seeds}
	building.primary = measure_construct_roots(parent, &building, pins)
	building.ready = building.primary == .None && building.cleanup == .None
	if !building.ready {
		measure_release_roots(&building, allocator)
	}
	out^ = building
	building = {}
	return out.primary if out.primary != .None else out.cleanup
}

@(private = "file")
measure_construct_roots :: proc(parent: posix.FD, roots: ^Measure_Roots, pins: [5]Measure_File_Pin) -> (err: dd.Error) {
	fixture := &roots.nodes[.Fixture]
	fixture.fd = parent
	fixture.stamp = retained_stat(parent) or_return
	fixture.id = measure_root_id(fixture.stamp)
	measure_root_shape(fixture.stamp, fixture.stamp.dev, 0o40700, 0) or_return
	fixture.path = measure_fd_route(parent) or_return
	measure_absolute_route(roots, fixture) or_return

	for pin, index in pins {
		bytes := measure_seed_bytes(roots.seeds, index)
		if u64(len(bytes)) != pin.bytes || len(bytes) == 0 ||
		   !measure_digest_matches(dd.digest_bytes(transmute([]u8)bytes), pin.sha256) {
			return .Pin
		}
	}
	first := measure_fd_route(roots.seeds.slots[0].fd) or_return
	first_route := measure_root_route(&first)
	separator := strings.last_index_byte(first_route, '/')
	if separator <= 0 || first_route[separator + 1:] != pins[0].name {
		return .Identity
	}
	seed_route := first_route[:separator]
	fixture_route := measure_root_route(&fixture.path)
	if measure_route_contains(fixture_route, seed_route) || measure_route_contains(seed_route, fixture_route) {
		return .Identity
	}
	seed_parent := &roots.seed_parent
	seed_parent.path.length = copy(seed_parent.path.bytes[:], seed_route)
	seed_parent.fd = measure_roots_open(posix.AT_FDCWD, measure_path_c(&seed_parent.path), MEASURE_DIR_OPEN) or_return
	seed_parent.owned = true
	seed_parent.stamp = retained_stat(seed_parent.fd) or_return
	seed_parent.id = measure_root_id(seed_parent.stamp)
	if seed_parent.id == fixture.id {
		return .Identity
	}
	measure_root_shape(seed_parent.stamp, seed_parent.stamp.dev, 0o40700, 0) or_return
	measure_check_root_seed(roots) or_return

	measure_root_listing(roots, fixture, nil) or_return
	still_empty := retained_stat(parent) or_return
	if still_empty != fixture.stamp {
		return .Identity
	}

	for node in Measure_Root_Node {
		if node == .Fixture {
			continue
		}
		measure_create_root_node(roots, node) or_return
		if node == .Store || node == .Release {
			measure_lock(roots.nodes[node].fd, 2 | 4) or_return
		}
		if node == .Workspace {
			workspace := &roots.nodes[node]
			lock := &roots.workspace_lock
			lock.fd = measure_roots_open(workspace.fd, ".", MEASURE_DIR_OPEN) or_return
			lock.owned = true
			stamp := retained_stat(lock.fd) or_return
			if stamp != workspace.stamp {
				return .Identity
			}
			measure_lock(lock.fd, 2 | 4) or_return
		}
	}
	// Freeze stable stamps only after the last child has been published.
	for index := int(Measure_Root_Node.Sentinel); index >= 0; index -= 1 {
		node := Measure_Root_Node(index)
		handle := &roots.nodes[node]
		stamp := retained_stat(handle.fd) or_return
		if !measure_fixed_stamp(stamp, handle.stamp) {
			return .Identity
		}
		if posix.S_ISDIR(stamp.mode) {
			measure_root_sync(handle.fd) or_return
		} else if stamp != handle.stamp {
			return .Identity
		}
		handle.stamp = stamp
	}
	return measure_recheck_roots(roots, initial = true)
}

@(private = "file")
MEASURE_DIR_OPEN :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC}
@(private = "file")
MEASURE_ROOT_TRIES :: 8

@(private = "file")
measure_path_c :: proc(path: ^Measure_Root_Path) -> cstring {
	return cstring(raw_data(path.bytes[:]))
}

@(private = "file")
measure_fd_route :: proc(fd: posix.FD) -> (Measure_Root_Path, dd.Error) {
	path: Measure_Root_Path
	for _ in 0 ..< MEASURE_ROOT_TRIES {
		// Darwin F_GETPATH, MAXPATHLEN bytes including the terminator.
		if posix.fcntl(fd, posix.FCNTL_Cmd(50), raw_data(path.bytes[:])) >= 0 {
			path.length = strings.index_byte(string(path.bytes[:]), 0)
			if path.length <= 1 || path.bytes[0] != '/' {
				return {}, .Identity
			}
			return path, .None
		}
		if posix.errno() != .EINTR {
			break
		}
	}
	return {}, .Identity
}

@(private = "file")
measure_route_contains :: proc(parent, child: string) -> bool {
	return child == parent || (len(child) > len(parent) && child[len(parent)] == '/' && strings.has_prefix(child, parent))
}

@(private = "file")
measure_root_id :: proc(stamp: Retained_Stamp) -> dd.Root_ID {
	return {u64(u32(stamp.dev)), u64(stamp.ino)}
}

@(private = "file")
measure_fixed_stamp :: proc(a, b: Retained_Stamp) -> bool {
	return a.dev == b.dev && a.ino == b.ino && a.mode == b.mode &&
	       a.uid == b.uid && a.gid == b.gid && a.flags == b.flags &&
	       a.created == b.created && a.generation == b.generation
}

@(private = "file")
measure_root_shape :: proc(stamp: Retained_Stamp, device: posix.dev_t, mode: u64, size: int) -> dd.Error {
	if device == 0 || stamp.dev != device || stamp.ino == 0 || u64(transmute(u16)stamp.mode) != mode ||
	   stamp.uid != posix.geteuid() || stamp.flags != 0 || stamp.links == 0 {
		return .Identity
	}
	if posix.S_ISREG(stamp.mode) && (stamp.links != 1 || stamp.size != posix.off_t(size)) {
		return .Identity
	}
	return .None
}

@(private = "file")
measure_no_acl :: proc(roots: ^Measure_Roots, fd: posix.FD) -> dd.Error {
	acl := measure_roots_acl_get(i32(fd), 0x100) // ACL_TYPE_EXTENDED
	if acl == nil {
		return .None if posix.errno() == .ENOENT else .IO
	}
	entry: rawptr
	status := measure_roots_acl_entry(acl, 0, &entry) // ACL_FIRST_ENTRY
	why := posix.errno()
	if measure_roots_acl_free(acl) != 0 {
		measure_cleanup_fault(roots)
		return .IO
	}
	return .None if status == -1 && why == .EINVAL && entry == nil else .Authority
}

@(private = "file")
measure_roots_open :: proc(parent: posix.FD, leaf: cstring, flags: posix.O_Flags,
	mode: posix.mode_t = {},
) -> (posix.FD, dd.Error) {
	for _ in 0 ..< MEASURE_ROOT_TRIES {
		fd := posix.openat(parent, leaf, flags, mode) if .CREAT in flags else posix.openat(parent, leaf, flags)
		if fd >= 0 {
			return fd, .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP, .EEXIST: return -1, .Identity
		case: return -1, .IO
		}
	}
	return -1, .IO
}

@(private = "file")
measure_cleanup_fault :: proc(roots: ^Measure_Roots) {
	if roots.cleanup == .None {
		roots.cleanup = .IO
	}
}

@(private = "file")
measure_close_root_fd :: proc(roots: ^Measure_Roots, fd: posix.FD) -> dd.Error {
	// On failure the descriptor number may already have been recycled.
	if posix.close(fd) != .OK {
		measure_cleanup_fault(roots)
		return .IO
	}
	return .None
}

@(private = "file")
measure_lock :: proc(fd: posix.FD, operation: i32) -> dd.Error {
	for _ in 0 ..< MEASURE_ROOT_TRIES {
		if measure_roots_flock(i32(fd), operation) == 0 {
			return .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .EAGAIN: return .Busy // Darwin EWOULDBLOCK.
		case: return .IO
		}
	}
	return .IO
}

@(private = "file")
measure_expect_contention :: proc(roots: ^Measure_Roots, handle: ^Measure_Root_Handle) -> (err: dd.Error) {
	probe := measure_roots_open(handle.fd, ".", MEASURE_DIR_OPEN) or_return
	stamp, stat_error := retained_stat(probe)
	err = stat_error
	if err == .None {
		if measure_root_id(stamp) != handle.id {
			err = .Identity
		} else {
			probe_error := measure_lock(probe, 2 | 4)
			#partial switch probe_error {
			case .Busy: // Required. No lock acquired.
			case .None: err = .Identity // Closing this independent probe drops only its own lock.
			case: err = probe_error
			}
		}
	}
	close_error := measure_close_root_fd(roots, probe)
	return err if err != .None else close_error
}

@(private = "file")
measure_same_route :: proc(fd: posix.FD, expected: string) -> (err: dd.Error) {
	actual := measure_fd_route(fd) or_return
	return .None if measure_root_route(&actual) == expected else .Identity
}

// Walk the kernel spelling without following any component symlink. Compare
// each held component with its two named observations and its exact prefix.
@(private = "file")
measure_absolute_route :: proc(roots: ^Measure_Roots, handle: ^Measure_Root_Handle) -> (err: dd.Error) {
	route := measure_root_route(&handle.path)
	measure_same_route(handle.fd, route) or_return
	current := measure_roots_open(posix.AT_FDCWD, "/", MEASURE_DIR_OPEN) or_return
	for begin := 1; begin < len(route); {
		end := strings.index_byte(route[begin:], '/')
		end = len(route) if end < 0 else begin + end
		leaf := route[begin:end]
		if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." ||
		   (end < len(route) && end + 1 == len(route)) {
			err = .Identity
			break
		}
		name: [256]u8
		copy(name[:], leaf)
		child, step_error := measure_route_edge(roots, current, cstring(raw_data(name[:])), route[:end])
		if step_error != .None {
			err = step_error
			break
		}
		close_error := measure_close_root_fd(roots, current)
		current = child
		if close_error != .None {
			err = close_error
			break
		}
		begin = end + 1
	}
	if err == .None {
		identity, stat_error := retained_stat(current)
		err = stat_error
		if err == .None && !measure_fixed_stamp(identity, handle.stamp) {
			err = .Identity
		}
	}
	close_error := measure_close_root_fd(roots, current)
	if err != .None {
		return err
	}
	if close_error != .None {
		return close_error
	}
	return measure_same_route(handle.fd, route)
}

@(private = "file")
measure_route_edge :: proc(roots: ^Measure_Roots, parent: posix.FD, leaf: cstring, prefix: string) -> (posix.FD, dd.Error) {
	named, named_error := retained_stat(parent, leaf)
	if named_error != .None || !posix.S_ISDIR(named.mode) {
		return -1, named_error if named_error != .None else .Identity
	}
	child, err := measure_roots_open(parent, leaf, MEASURE_DIR_OPEN)
	if err != .None {
		return -1, err
	}
	err = measure_check_edge(parent, child, leaf, named, prefix, false)
	if err != .None {
		measure_close_root_fd(roots, child)
		return -1, err
	}
	return child, .None
}

@(private = "file")
measure_check_edge :: proc(parent, fd: posix.FD, leaf: cstring, expected: Retained_Stamp,
	route: string, full: bool,
) -> (err: dd.Error) {
	held := retained_stat(fd) or_return
	named := retained_stat(parent, leaf) or_return
	if !measure_fixed_stamp(held, expected) || !measure_fixed_stamp(named, held) ||
	   (full && (expected != held || named != held)) {
		return .Identity
	}
	return measure_same_route(fd, route)
}

@(private = "file")
measure_check_root_seed :: proc(roots: ^Measure_Roots) -> (err: dd.Error) {
	seed_parent := &roots.seed_parent
	measure_absolute_route(roots, seed_parent) or_return
	measure_no_acl(roots, seed_parent.fd) or_return
	seed := roots.seeds
	measure_check_seeds(seed_parent.fd, seed) or_return
	if seed.parent_stamp != seed_parent.stamp {
		return .Identity
	}
	pins := MEASURE_SEED.slots
	for &slot, index in seed.slots {
		route := measure_fd_route(slot.fd) or_return
		base := measure_root_route(&seed_parent.path)
		path := measure_root_route(&route)
		if !measure_route_contains(base, path) || len(path) <= len(base) || path[len(base) + 1:] != pins[index].name {
			return .Identity
		}
		measure_root_shape(slot.stamp, seed_parent.stamp.dev, 0o100600, len(slot.storage)) or_return
		measure_no_acl(roots, slot.fd) or_return
	}
	return .None
}

@(private = "file")
measure_child_route :: proc(parent: ^Measure_Root_Path, leaf: string) -> (Measure_Root_Path, dd.Error) {
	path := parent^
	end := parent.length + 1 + len(leaf)
	if end >= len(path.bytes) {
		return {}, .Bounds
	}
	path.bytes[parent.length] = '/'
	copy(path.bytes[parent.length + 1:end], leaf)
	path.bytes[end] = 0
	path.length = end
	return path, .None
}

@(private = "file")
measure_export_bytes :: proc(roots: ^Measure_Roots, node: Measure_Root_Node) -> (string, dd.Error) {
	#partial switch node {
	case .Sentinel: return "keep", .None
	case .Odin:
		path := measure_root_route(&roots.nodes[node].path)
		base := roots.nodes[.Tools].path.length + 1
		file := MEASURE_TOOL_FILES[0]
		return file.bytes, .None if path[base:] == file.path else .Pin
	case:
		for source, index in MEASURE_SOURCE_NODES {
			if source == node {
				path := measure_root_route(&roots.nodes[node].path)
				base := roots.nodes[.Source].path.length + 1
				files := MEASURE_SOURCE_FILES
				file := files[index]
				return file.bytes, .None if path[base:] == file.path else .Pin
			}
		}
	}
	return "", .Invalid
}

@(private = "file")
measure_create_root_node :: proc(roots: ^Measure_Roots, node: Measure_Root_Node) -> (err: dd.Error) {
	spec := measure_root_spec(node)
	parent := &roots.nodes[spec.parent]
	handle := &roots.nodes[node]
	handle.path = measure_child_route(&parent.path, string(spec.leaf)) or_return
	directory := spec.mode < 0o100000
	created: Retained_Stamp
	if directory {
		for attempt in 0 ..< MEASURE_ROOT_TRIES {
			if posix.mkdirat(parent.fd, spec.leaf, posix.S_IRWXU) == .OK {
				break
			}
			if posix.errno() != .EINTR || attempt == MEASURE_ROOT_TRIES - 1 {
				return .IO
			}
		}
		created = retained_stat(parent.fd, spec.leaf) or_return
		handle.fd = measure_roots_open(parent.fd, spec.leaf, MEASURE_DIR_OPEN) or_return
	} else {
		handle.fd = measure_roots_open(parent.fd, spec.leaf,
			{.RDWR, .CREAT, .EXCL, .NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC}, {.IRUSR, .IWUSR}) or_return
	}
	handle.owned = true
	handle.stamp = retained_stat(handle.fd) or_return
	handle.id = measure_root_id(handle.stamp)
	if !directory {
		created = handle.stamp
	}
	measure_check_edge(parent.fd, handle.fd, spec.leaf, created, measure_root_route(&handle.path), true) or_return
	device := roots.nodes[.Fixture].stamp.dev
	creation_mode: u64 = 0o40700 if directory else 0o100600
	measure_root_shape(created, device, creation_mode, 0) or_return
	if handle.id == roots.seed_parent.id {
		return .Identity
	}
	for slot in roots.seeds.slots {
		if handle.id == measure_root_id(slot.stamp) {
			return .Identity
		}
	}
	for previous in Measure_Root_Node {
		if previous >= node {
			break
		}
		if handle.id == roots.nodes[previous].id {
			return .Identity
		}
	}
	measure_no_acl(roots, handle.fd) or_return
	if directory {
		measure_root_listing(roots, handle, nil) or_return
	}
	bytes := ""
	if !directory {
		bytes = measure_export_bytes(roots, node) or_return
		measure_root_write(handle.fd, bytes) or_return
	}
	if spec.mode != creation_mode {
		final_mode := transmute(posix.mode_t)u16(spec.mode & 0o777)
		measure_root_chmod(handle.fd, final_mode) or_return
	}
	measure_root_sync(handle.fd) or_return
	handle.stamp = retained_stat(handle.fd) or_return
	if measure_root_id(handle.stamp) != handle.id || handle.stamp.created != created.created ||
	   handle.stamp.generation != created.generation || handle.stamp.gid != created.gid {
		return .Identity
	}
	measure_root_shape(handle.stamp, device, spec.mode, len(bytes)) or_return
	return measure_check_edge(parent.fd, handle.fd, spec.leaf, handle.stamp, measure_root_route(&handle.path), true)
}

@(private = "file")
measure_root_chmod :: proc(fd: posix.FD, mode: posix.mode_t) -> dd.Error {
	for _ in 0 ..< MEASURE_ROOT_TRIES {
		if posix.fchmod(fd, mode) == .OK {
			return .None
		}
		if posix.errno() != .EINTR {
			break
		}
	}
	return .IO
}

@(private = "file")
measure_root_sync :: proc(fd: posix.FD) -> dd.Error {
	for _ in 0 ..< MEASURE_ROOT_TRIES {
		if posix.fsync(fd) == .OK {
			return .None
		}
		if posix.errno() != .EINTR {
			break
		}
	}
	return .IO
}

@(private = "file")
measure_root_write :: proc(fd: posix.FD, bytes: string) -> dd.Error {
	for offset, retries := 0, 0; offset < len(bytes); {
		remaining := bytes[offset:]
		count := posix.pwrite(fd, raw_data(remaining), uint(len(remaining)), posix.off_t(offset))
		if count > 0 && count <= len(remaining) {
			offset += int(count)
			retries = 0
		} else if count < 0 && posix.errno() == .EINTR && retries < MEASURE_ROOT_TRIES - 1 {
			retries += 1
		} else {
			return .IO
		}
	}
	return .None
}

@(private = "file")
Measure_Nodes :: bit_set[Measure_Root_Node]

@(private = "file")
measure_children :: proc(node: Measure_Root_Node) -> Measure_Nodes {
	children: Measure_Nodes
	for spec, child in MEASURE_ROOT_SPECS {
		if child != .Fixture && spec.parent == node {
			children += {child}
		}
	}
	return children
}

@(private = "file")
measure_root_listing :: proc(roots: ^Measure_Roots, directory: ^Measure_Root_Handle, expected: Measure_Nodes) -> (err: dd.Error) {
	before := retained_stat(directory.fd) or_return
	scan := measure_roots_open(directory.fd, ".", MEASURE_DIR_OPEN) or_return
	scan_stamp, stat_error := retained_stat(scan)
	err = stat_error
	if err == .None && scan_stamp != before {
		err = .Identity
	}
	stream: posix.DIR
	if err == .None {
		for _ in 0 ..< MEASURE_ROOT_TRIES {
			stream = posix.fdopendir(scan)
			if stream != nil || posix.errno() != .EINTR {
				break
			}
		}
		if stream == nil {
			err = .IO
		}
	}
	if stream != nil {
		err = measure_listing_entries(roots, stream, expected)
		if posix.closedir(stream) != .OK {
			measure_cleanup_fault(roots)
			if err == .None {
				err = .IO
			}
		}
	} else {
		measure_close_root_fd(roots, scan)
	}
	if err != .None {
		return err
	}
	after := retained_stat(directory.fd) or_return
	return .None if before == after else .Identity
}

@(private = "file")
measure_listing_entries :: proc(roots: ^Measure_Roots, stream: posix.DIR, expected: Measure_Nodes) -> (err: dd.Error) {
	left := expected
	dot, dotdot: bool
	for _ in 0 ..< card(expected) + 3 {
		item: ^posix.dirent
		for attempt in 0 ..< MEASURE_ROOT_TRIES {
			posix.set_errno(.NONE)
			item = posix.readdir(stream)
			if item != nil || posix.errno() == .NONE {
				break
			}
			if posix.errno() != .EINTR || attempt == MEASURE_ROOT_TRIES - 1 {
				return .IO
			}
		}
		if item == nil {
			return .None if left == {} else .Membership
		}
		length := int(item.d_namelen)
		if length <= 0 || length >= len(item.d_name) ||
		   int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + length || item.d_name[length] != 0 {
			return .Membership
		}
		name := string(item.d_name[:length])
		switch name {
		case ".":
			if dot {
				return .Membership
			}
			dot = true
		case "..":
			if dotdot {
				return .Membership
			}
			dotdot = true
		case:
			found := false
			for child in left {
				if string(measure_root_spec(child).leaf) == name {
					if item.d_ino != roots.nodes[child].stamp.ino {
						return .Identity
					}
					left -= {child}
					found = true
					break
				}
			}
			if !found {
				return .Membership
			}
		}
	}
	return .Membership
}

@(private = "file")
Measure_Read_Bytes :: struct {
	data: [64]u8,
	length: int,
}

@(private = "file")
measure_read_root_file :: proc(fd: posix.FD, expected: string) -> (Measure_Read_Bytes, dd.Error) {
	result: Measure_Read_Bytes
	if len(expected) >= len(result.data) {
		return {}, .Bounds
	}
	for attempt := 0; result.length < len(expected) + 1; {
		remaining := len(expected) + 1 - result.length
		count := posix.pread(fd, &result.data[result.length], uint(remaining),
			posix.off_t(result.length))
		if count == 0 {
			if result.length != len(expected) {
				return {}, .Membership
			}
			if string(result.data[:result.length]) != expected {
				return {}, .Pin
			}
			return result, .None
		}
		if count > 0 && count <= remaining {
			result.length += int(count)
			attempt = 0
		} else if count < 0 && posix.errno() == .EINTR && attempt < MEASURE_ROOT_TRIES - 1 {
			attempt += 1
		} else {
			return {}, .IO
		}
	}
	return {}, .Membership
}

@(private = "file")
Measure_Preimage :: struct {
	data: [4096]u8,
	length: int,
}

@(private = "file")
measure_preimage_number :: proc(out: ^Measure_Preimage, value: u64) -> dd.Error {
	if len(out.data) - out.length < 8 {
		return .Bounds
	}
	wire := u64be(value)
	bytes := transmute([8]u8)wire
	copy(out.data[out.length:][:8], bytes[:])
	out.length += 8
	return .None
}

@(private = "file")
measure_preimage_blob :: proc(out: ^Measure_Preimage, bytes: []u8) -> (err: dd.Error) {
	measure_preimage_number(out, u64(len(bytes))) or_return
	if len(out.data) - out.length < len(bytes) {
		return .Bounds
	}
	out.length += copy(out.data[out.length:], bytes)
	return .None
}

@(private = "file")
measure_snapshot_tree :: proc(out: ^Measure_Preimage, directory: Measure_Root_Node,
	stamps: ^[Measure_Root_Node]Retained_Stamp, files: ^[Measure_Root_Node]Measure_Read_Bytes,
) -> (err: dd.Error) {
	children := measure_children(directory)
	measure_preimage_number(out, u64(card(children))) or_return
	previous := ""
	// The fixed table is in byte order within each directory. Check that
	// order whenever encoding it, after proving the exact on-disk listing.
	for child in children {
		leaf := string(measure_root_spec(child).leaf)
		if leaf <= previous {
			return .Pin
		}
		previous = leaf
		measure_preimage_blob(out, transmute([]u8)leaf) or_return
		stamp := stamps[child]
		measure_preimage_number(out, u64(transmute(u16)stamp.mode)) or_return
		if posix.S_ISDIR(stamp.mode) {
			measure_snapshot_tree(out, child, stamps, files) or_return
		} else {
			file := &files[child]
			measure_preimage_blob(out, file.data[:file.length]) or_return
		}
	}
	return .None
}

@(private = "file")
measure_digest_matches :: proc(actual: dd.Digest, pin: string) -> bool {
	expected: dd.Digest
	decoded, ok := hex.decode_into_buffer(transmute([]u8)pin, expected[:])
	return ok && len(decoded) == len(expected) && actual == expected
}

@(private = "file")
measure_snapshot_pin :: proc(node: Measure_Root_Node, expected: string, stamps: ^[Measure_Root_Node]Retained_Stamp,
	files: ^[Measure_Root_Node]Measure_Read_Bytes,
) -> (digest: dd.Digest, err: dd.Error) {
	preimage: Measure_Preimage
	if node == .Hako_Archive {
		archive := &files[node]
		measure_preimage_blob(&preimage, archive.data[:archive.length]) or_return
	} else {
		domain: string : "noko-desktop-input-tree/v1"
		measure_preimage_blob(&preimage, transmute([]u8)domain) or_return
		measure_snapshot_tree(&preimage, node, stamps, files) or_return
	}
	digest = dd.digest_bytes(preimage.data[:preimage.length])
	return digest, .None if measure_digest_matches(digest, expected) else .Pin
}

@(private = "file")
measure_verify_export_pins :: proc(roots: ^Measure_Roots, stamps: ^[Measure_Root_Node]Retained_Stamp,
	files: ^[Measure_Root_Node]Measure_Read_Bytes, initial: bool,
) -> (err: dd.Error) {
	source := measure_snapshot_pin(.Source, MEASURE_SEED.snapshot, stamps, files) or_return
	tool := measure_snapshot_pin(.Tools, MEASURE_SEED.tool, stamps, files) or_return
	components := [?]Measure_Root_Node{.Emaki, .Hako_Archive, .TLS, .Soko}
	names := [?]string{"emaki", "hako-sqlite", "http-tls", "soko"}
	pins := MEASURE_SEED.dependencies
	dependencies: [4]dd.Dependency
	for node, index in components {
		if pins[index].name != names[index] {
			return .Pin
		}
		digest := measure_snapshot_pin(node, pins[index].sha256, stamps, files) or_return
		dependencies[index] = {names[index], digest}
	}
	if initial {
		roots.source_pin, roots.tool_pin, roots.dependencies = source, tool, dependencies
	} else if roots.source_pin != source || roots.tool_pin != tool || roots.dependencies != dependencies {
		return .Pin
	}
	return .None
}

@(private)
measure_check_roots :: proc(roots: ^Measure_Roots) -> dd.Error {
	if roots == nil || !roots.ready {
		return .Invalid
	}
	roots.recheck = measure_recheck_roots(roots, initial = false)
	if roots.recheck != .None || roots.cleanup != .None {
		roots.ready = false
	}
	return roots.recheck if roots.recheck != .None else roots.cleanup
}

@(private = "file")
measure_recheck_roots :: proc(roots: ^Measure_Roots, initial: bool) -> (err: dd.Error) {
	fixture := &roots.nodes[.Fixture]
	measure_absolute_route(roots, fixture) or_return
	measure_check_root_seed(roots) or_return
	stamps: [Measure_Root_Node]Retained_Stamp
	files: [Measure_Root_Node]Measure_Read_Bytes
	for &handle, node in roots.nodes {
		stamp := retained_stat(handle.fd) or_return
		// These three directories are later used for stage/receipt artifacts
		// and the measured namespace. Their ongoing census belongs to those
		// consumers. Still require fixed metadata and a stable observation.
		mutable := node == .Store || node == .Workspace || node == .Release
		release_unchanged := node == .Release && roots.workspace_lock.owned
		if !measure_fixed_stamp(stamp, handle.stamp) ||
		   ((!mutable || initial || release_unchanged) && stamp != handle.stamp) {
			return .Identity
		}
		stamps[node] = stamp
		measure_no_acl(roots, handle.fd) or_return
		spec := measure_root_spec(node)
		if node != .Fixture {
			parent := &roots.nodes[spec.parent]
			measure_check_edge(parent.fd, handle.fd, spec.leaf, stamp, measure_root_route(&handle.path), true) or_return
		}
		if posix.S_ISDIR(stamp.mode) {
			if !mutable || initial || release_unchanged {
				measure_root_listing(roots, &handle, measure_children(node)) or_return
			}
		} else {
			expected := measure_export_bytes(roots, node) or_return
			files[node] = measure_read_root_file(handle.fd, expected) or_return
		}
	}
	measure_verify_export_pins(roots, &stamps, &files, initial) or_return
	measure_expect_contention(roots, &roots.nodes[.Store]) or_return
	measure_expect_contention(roots, &roots.nodes[.Release]) or_return
	if roots.workspace_lock.owned {
		measure_expect_contention(roots, &roots.nodes[.Workspace]) or_return
	}
	measure_check_root_seed(roots) or_return
	for index := int(Measure_Root_Node.Sentinel); index > 0; index -= 1 {
		node := Measure_Root_Node(index)
		spec := measure_root_spec(node)
		handle := &roots.nodes[node]
		measure_check_edge(roots.nodes[spec.parent].fd, handle.fd, spec.leaf, stamps[node],
			measure_root_route(&handle.path), true) or_return
	}
	end := retained_stat(fixture.fd) or_return
	if end != stamps[.Fixture] {
		return .Identity
	}
	return measure_absolute_route(roots, fixture)
}

// The baseline owner calls this once, after checking the original baseline.
// The lock description is dedicated to this owner and is never lent out.
@(private)
measure_unlock_workspace :: proc(roots: ^Measure_Roots) -> (err: dd.Error) {
	if roots == nil || !roots.ready || !roots.workspace_lock.owned {
		return .Invalid
	}
	measure_check_roots(roots) or_return
	err = measure_drop_root_handle(roots, &roots.workspace_lock)
	if err != .None {
		roots.ready = false
		roots.recheck = err
	}
	return err
}

@(private = "file")
measure_drop_root_handle :: proc(roots: ^Measure_Roots, handle: ^Measure_Root_Handle) -> dd.Error {
	if !handle.owned {
		return .None
	}
	fd := handle.fd
	handle.fd, handle.owned = -1, false
	return measure_close_root_fd(roots, fd)
}

@(private)
measure_release_roots :: proc(roots: ^Measure_Roots, allocator: mem.Allocator) -> dd.Error {
	if roots == nil {
		return .Invalid
	}
	if !roots.active {
		return .None
	}
	if roots.allocator != allocator {
		return .Invalid
	}
	roots.ready = false
	err: dd.Error
	for index := int(Measure_Root_Node.Sentinel); index > 0; index -= 1 {
		node := Measure_Root_Node(index)
		if node == .Workspace {
			if measure_drop_root_handle(roots, &roots.workspace_lock) != .None {
				err = .IO
			}
		}
		if measure_drop_root_handle(roots, &roots.nodes[node]) != .None {
			err = .IO
		}
	}
	if measure_drop_root_handle(roots, &roots.seed_parent) != .None {
		err = .IO
	}
	roots.nodes = {}
	roots.seed_parent, roots.workspace_lock = {}, {}
	roots.seeds = nil
	roots.allocator = {}
	roots.active = false
	return err
}

@(private = "file")
MEASURE_ROOT_TEST_PINS :: [5]Measure_File_Pin{
	{"main.bin", 1, "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"},
	{"cli.bin", 1, "3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d"},
	{"storage.bin", 1, "2e7d2c03a9507ae265ecf5b5356885a53393a2029d241394997265a1a25aefc6"},
	{"Info.plist", 1, "18ac3e7343f016890c510e93f935261169d9e3f565436429830faf0934f4f8e4"},
	{"icon.bin", 1, "3f79bb7b435b05321651daefd374cdc681dc06faa65e374e38337b88ca046dea"},
}

@(private = "file")
Measure_Root_Test_Run :: struct {
	fixture, seed_dir: posix.FD,
	seed: Measure_Seed,
}

@(private = "file")
measure_root_test_directory :: proc() -> (posix.FD, dd.Error) {
	// Only the unit tests use TMPDIR. The constructor exclusively accepts FDs.
	tmp := posix.getenv("TMPDIR")
	if tmp == nil {
		return -1, .Invalid
	}
	base := string(tmp)
	suffix :: "/noko measure roots.XXXXXXXX"
	path: [1024]u8
	if len(base) == 0 || base[0] != '/' || len(base) + len(suffix) >= len(path) {
		return -1, .Bounds
	}
	copy(path[:], base)
	copy(path[len(base):], suffix)
	name := posix.mkdtemp(raw_data(path[:]))
	if name == nil {
		return -1, .IO
	}
	return measure_roots_open(posix.AT_FDCWD, name, MEASURE_DIR_OPEN)
}

@(private = "file")
measure_root_test_setup :: proc(run: ^Measure_Root_Test_Run) -> (err: dd.Error) {
	run.fixture, run.seed_dir = -1, -1
	run.fixture = measure_root_test_directory() or_return
	run.seed_dir = measure_root_test_directory() or_return
	leaves := [?]cstring{"main.bin", "cli.bin", "storage.bin", "Info.plist", "icon.bin"}
	bytes := [?]string{"a", "b", "c", "d", "e"}
	for leaf, index in leaves {
		fd := measure_roots_open(run.seed_dir, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR}) or_return
		err = measure_root_chmod(fd, {.IRUSR, .IWUSR})
		if err == .None {
			err = measure_root_write(fd, bytes[index])
		}
		if posix.close(fd) != .OK && err == .None {
			err = .IO
		}
		if err != .None {
			return err
		}
		slot := &run.seed.slots[index]
		slot.fd = measure_roots_open(run.seed_dir, leaf, {.NOFOLLOW, .CLOEXEC}) or_return
		slot.opened = true
		slot.stamp = retained_stat(slot.fd) or_return
		slot.storage = bytes[index]
		slot.digest = dd.digest_bytes(transmute([]u8)slot.storage)
	}
	run.seed.parent_stamp = retained_stat(run.seed_dir) or_return
	run.seed.active, run.seed.ready = true, true
	return .None
}

@(private = "file")
measure_root_test_close :: proc(t: ^testing.T, run: ^Measure_Root_Test_Run) {
	for index := len(run.seed.slots) - 1; index >= 0; index -= 1 {
		slot := &run.seed.slots[index]
		if slot.opened {
			testing.expect_value(t, posix.close(slot.fd), posix.result.OK)
		}
	}
	if run.seed_dir >= 0 {
		testing.expect_value(t, posix.close(run.seed_dir), posix.result.OK)
	}
	if run.fixture >= 0 {
		testing.expect_value(t, posix.close(run.fixture), posix.result.OK)
	}
	// The coordinator removes the isolated run directory.
}

@(test)
work_measure_roots_shape_pins_and_locks :: proc(t: ^testing.T) {
	run: Measure_Root_Test_Run
	setup := measure_root_test_setup(&run)
	defer { measure_root_test_close(t, &run) }
	if !testing.expect_value(t, setup, dd.Error.None) {
		return
	}
	allocator := context.allocator
	roots: Measure_Roots
	defer { testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None) }
	testing.expect_value(t, measure_open_roots(run.fixture, &run.seed, &roots, allocator), dd.Error.Pin)
	if !testing.expect_value(t, measure_open_roots_with_pins(run.fixture, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.None) {
		return
	}
	testing.expect_value(t, measure_open_roots(run.fixture, &run.seed, &roots, allocator), dd.Error.Invalid)
	testing.expect_value(t, measure_release_roots(&roots, mem.nil_allocator()), dd.Error.Invalid)
	for node in ([?]Measure_Root_Node{.Store, .Workspace, .Source, .Tools, .Release}) {
		handle := &roots.nodes[node]
		testing.expect(t, handle.owned && handle.id.inode != 0)
		testing.expect(t, posix.S_ISDIR(handle.stamp.mode) && handle.stamp.mode - posix.S_IFMT == posix.S_IRWXU)
		route := measure_root_route(&handle.path)
		leaf := string(measure_root_spec(node).leaf)
		slash := strings.last_index_byte(route, '/')
		testing.expect(t, slash > 0 && route[slash + 1:] == leaf)
	}
	testing.expect_value(t, roots.nodes[.Sentinel].stamp.size, posix.off_t(4))
	testing.expect(t, measure_digest_matches(roots.source_pin, MEASURE_SEED.snapshot))
	testing.expect(t, measure_digest_matches(roots.tool_pin, MEASURE_SEED.tool))
	pins := MEASURE_SEED.dependencies
	for dependency, index in roots.dependencies {
		testing.expect_value(t, dependency.name, pins[index].name)
		testing.expect(t, measure_digest_matches(dependency.identity, pins[index].sha256))
	}
	workspace := roots.nodes[.Workspace].fd
	probe, probe_error := measure_roots_open(workspace, ".", MEASURE_DIR_OPEN)
	if !testing.expect_value(t, probe_error, dd.Error.None) {
		return
	}
	defer { testing.expect_value(t, posix.close(probe), posix.result.OK) }
	testing.expect_value(t, measure_lock(probe, 2 | 4), dd.Error.Busy)
	testing.expect_value(t, measure_check_roots(&roots), dd.Error.None)
	testing.expect_value(t, measure_unlock_workspace(&roots), dd.Error.None)
	testing.expect_value(t, measure_unlock_workspace(&roots), dd.Error.Invalid)
	testing.expect_value(t, measure_lock(probe, 2 | 4), dd.Error.None)
	testing.expect_value(t, measure_check_roots(&roots), dd.Error.None)
	for node in ([?]Measure_Root_Node{.Store, .Release}) {
		testing.expect_value(t, measure_expect_contention(&roots, &roots.nodes[node]), dd.Error.None)
	}
	testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None)
	testing.expect_value(t, posix.fcntl(workspace, .GETFD), -1)
	testing.expect(t, posix.fcntl(run.fixture, .GETFD) >= 0 && posix.fcntl(run.seed.slots[0].fd, .GETFD) >= 0)
	testing.expect_value(t, measure_check_roots(&roots), dd.Error.Invalid)
	for leaf in ([?]cstring{"run owner", "release parent"}) {
		fd, err := measure_roots_open(run.fixture, leaf, MEASURE_DIR_OPEN)
		if testing.expect_value(t, err, dd.Error.None) {
			testing.expect_value(t, measure_lock(fd, 2 | 4), dd.Error.None)
			testing.expect_value(t, posix.close(fd), posix.result.OK)
		}
	}
}

@(test)
work_measure_roots_rejects_parent_shape_and_overlap :: proc(t: ^testing.T) {
	run: Measure_Root_Test_Run
	setup := measure_root_test_setup(&run)
	defer { measure_root_test_close(t, &run) }
	if !testing.expect_value(t, setup, dd.Error.None) {
		return
	}
	allocator := context.allocator
	roots: Measure_Roots
	defer { testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None) }
	testing.expect_value(t, measure_open_roots_with_pins(-1, &run.seed, &roots, allocator, MEASURE_ROOT_TEST_PINS), dd.Error.IO)
	testing.expect_value(t, measure_open_roots_with_pins(run.seed_dir, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.Identity)
	if !testing.expect_value(t, posix.mkdirat(run.seed_dir, "nested fixture", posix.S_IRWXU), posix.result.OK) {
		return
	}
	nested, err := measure_roots_open(run.seed_dir, "nested fixture", MEASURE_DIR_OPEN)
	if !testing.expect_value(t, err, dd.Error.None) {
		return
	}
	defer { testing.expect_value(t, posix.close(nested), posix.result.OK) }
	testing.expect_value(t, measure_open_roots_with_pins(nested, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.Identity)
	if !testing.expect_value(t, posix.fchmod(run.fixture, posix.S_IRWXU | {.IRGRP}), posix.result.OK) {
		return
	}
	testing.expect_value(t, measure_open_roots_with_pins(run.fixture, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.Identity)
	if !testing.expect_value(t, posix.fchmod(run.fixture, posix.S_IRWXU), posix.result.OK) {
		return
	}
	// Restore the seed's exact membership before testing a preoccupied parent.
	if !testing.expect_value(t, posix.unlinkat(run.seed_dir, "nested fixture", {.REMOVEDIR}), posix.result.OK) {
		return
	}
	run.seed.parent_stamp, err = retained_stat(run.seed_dir)
	if !testing.expect_value(t, err, dd.Error.None) ||
	   !testing.expect_value(t, posix.symlinkat("other", run.fixture, "run owner"), posix.result.OK) {
		return
	}
	testing.expect_value(t, measure_open_roots_with_pins(run.fixture, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.Membership)
	testing.expect(t, !roots.active && !roots.ready && !roots.seed_parent.owned)
	testing.expect_value(t, roots.cleanup, dd.Error.None)
}

@(test)
work_measure_roots_detects_tampering :: proc(t: ^testing.T) {
	Change :: enum { Content, Mode, Alias, Replacement, Extra, Lost_Lock, Seed }
	for change in Change {
		run: Measure_Root_Test_Run
		setup := measure_root_test_setup(&run)
		defer { measure_root_test_close(t, &run) }
		if !testing.expect_value(t, setup, dd.Error.None) {
			continue
		}
		allocator := context.allocator
		roots: Measure_Roots
		defer { testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None) }
		if !testing.expect_value(t, measure_open_roots_with_pins(run.fixture, &run.seed, &roots, allocator,
			MEASURE_ROOT_TEST_PINS), dd.Error.None) {
			continue
		}
		release := roots.nodes[.Release].fd
		tools := roots.nodes[.Tools].fd
		switch change {
		case .Content:
			sentinel := roots.nodes[.Sentinel].fd
			testing.expect_value(t, measure_root_write(sentinel, "gone"), dd.Error.None)
			_, read_error := measure_read_root_file(sentinel, "keep")
			testing.expect_value(t, read_error, dd.Error.Pin)
		case .Mode:
			testing.expect_value(t, posix.fchmod(roots.nodes[.Odin].fd, {.IRUSR, .IWUSR}), posix.result.OK)
		case .Alias:
			if testing.expect_value(t, posix.renameat(tools, "odin", tools, "moved"), posix.result.OK) &&
			   testing.expect_value(t, posix.renameat(tools, "moved", tools, "Odin"), posix.result.OK) {
				testing.expect_value(t, measure_root_listing(&roots, &roots.nodes[.Tools], {.Odin}), dd.Error.Membership)
			}
		case .Replacement:
			if testing.expect_value(t, posix.renameat(release, "sentinel", release, "moved"), posix.result.OK) {
				testing.expect_value(t, posix.linkat(release, "moved", release, "sentinel", {}), posix.result.OK)
			}
		case .Extra:
			testing.expect_value(t, posix.mkdirat(roots.nodes[.Source].fd, "stray", posix.S_IRWXU), posix.result.OK)
		case .Lost_Lock:
			// Test-only loss of an unshared original description's lock.
			testing.expect_value(t, measure_lock(roots.nodes[.Store].fd, 8), dd.Error.None)
		case .Seed:
			testing.expect_value(t, posix.renameat(run.seed_dir, "icon.bin", run.seed_dir, "moved"), posix.result.OK)
		}
		result := measure_check_roots(&roots)
		testing.expect(t, result != .None && !roots.ready && roots.active)
		testing.expect_value(t, measure_check_roots(&roots), dd.Error.Invalid)
	}
}

@(test)
work_measure_roots_release_reports_bad_close :: proc(t: ^testing.T) {
	run: Measure_Root_Test_Run
	setup := measure_root_test_setup(&run)
	defer { measure_root_test_close(t, &run) }
	if !testing.expect_value(t, setup, dd.Error.None) {
		return
	}
	allocator := context.allocator
	roots: Measure_Roots
	defer { testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None) }
	if !testing.expect_value(t, measure_open_roots_with_pins(run.fixture, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.None) {
		return
	}
	sentinel, store := roots.nodes[.Sentinel].fd, roots.nodes[.Store].fd
	testing.expect_value(t, posix.close(sentinel), posix.result.OK)
	testing.expect_value(t, measure_check_roots(&roots), dd.Error.IO)
	testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.IO)
	testing.expect_value(t, roots.primary, dd.Error.None)
	testing.expect_value(t, roots.recheck, dd.Error.IO)
	testing.expect_value(t, roots.cleanup, dd.Error.IO)
	testing.expect_value(t, posix.fcntl(store, .GETFD), -1)
	testing.expect(t, posix.fcntl(run.fixture, .GETFD) >= 0)
	testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None)
}

@(test)
work_measure_roots_unwinds_partial_creation :: proc(t: ^testing.T) {
	run: Measure_Root_Test_Run
	setup := measure_root_test_setup(&run)
	defer { measure_root_test_close(t, &run) }
	if !testing.expect_value(t, setup, dd.Error.None) {
		return
	}
	// Enough room for the custody roots and locks, but not the Hako leaf.
	// Create the long route using short descriptor-relative components.
	target :: 985
	base, route_error := measure_fd_route(run.fixture)
	if !testing.expect_value(t, route_error, dd.Error.None) ||
	   !testing.expect(t, base.length < target - 1) {
		return
	}
	nested := run.fixture
	defer {
		if nested != run.fixture {
			testing.expect_value(t, posix.close(nested), posix.result.OK)
		}
	}
	for remaining := target - base.length; remaining > 0; {
		step := min(180, remaining)
		if remaining - step == 1 {
			step -= 1
		}
		name: [180]u8
		for &byte in name[:step - 1] {
			byte = 'n'
		}
		leaf := cstring(raw_data(name[:]))
		if !testing.expect_value(t, posix.mkdirat(nested, leaf, posix.S_IRWXU), posix.result.OK) {
			return
		}
		next, err := measure_roots_open(nested, leaf, MEASURE_DIR_OPEN)
		if !testing.expect_value(t, err, dd.Error.None) {
			return
		}
		if nested != run.fixture {
			testing.expect_value(t, posix.close(nested), posix.result.OK)
		}
		nested = next
		remaining -= step
	}
	allocator := context.allocator
	roots: Measure_Roots
	defer { testing.expect_value(t, measure_release_roots(&roots, allocator), dd.Error.None) }
	testing.expect_value(t, measure_open_roots_with_pins(nested, &run.seed, &roots, allocator,
		MEASURE_ROOT_TEST_PINS), dd.Error.Bounds)
	testing.expect_value(t, roots.primary, dd.Error.Bounds)
	testing.expect_value(t, roots.cleanup, dd.Error.None)
	testing.expect(t, !roots.active && !roots.ready && !roots.workspace_lock.owned && !roots.seed_parent.owned)
	// The borrowed fixture was left open. The published names are still
	// present for adjudication, and each held lock has been dropped.
	for leaf in ([?]cstring{"run owner", "release parent"}) {
		fd, err := measure_roots_open(nested, leaf, MEASURE_DIR_OPEN)
		if !testing.expect_value(t, err, dd.Error.None) {
			continue
		}
		testing.expect_value(t, measure_lock(fd, 2 | 4), dd.Error.None)
		if leaf == "run owner" {
			workspace, workspace_error := measure_roots_open(fd, "workspace", MEASURE_DIR_OPEN)
			if testing.expect_value(t, workspace_error, dd.Error.None) {
				testing.expect_value(t, measure_lock(workspace, 2 | 4), dd.Error.None)
				testing.expect_value(t, posix.close(workspace), posix.result.OK)
			}
		}
		testing.expect_value(t, posix.close(fd), posix.result.OK)
	}
}
