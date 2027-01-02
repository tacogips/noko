#+build darwin
#+vet explicit-allocators

package imagenative

import "core:mem"
import di ".."
import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"

foreign import tool_preflight_libc "system:c"
@(default_calling_convention = "c")
foreign tool_preflight_libc {
	@(private, link_name = "clock_gettime_nsec_np")
	tool_preflight_clock :: proc(clock: i32) -> u64 ---
	@(private, link_name = "acl_get_fd_np")
	tool_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_get_entry")
	tool_acl_entry :: proc(acl: rawptr, kind: i32, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_free")
	tool_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "arc4random_buf")
	tool_preflight_random :: proc(buffer: rawptr, size: uint) ---
}

// Independent installation evidence. Each component is pinned in order from
// slash, including the exact developer root where applicable.
Tool_Install_Pins :: struct {
	edges: []dd.Root_ID,
	developer_root: dd.Root_ID,
	max_length: u64,
}

// The existing operation owner supplies this observation synchronously. The
// booleans describe enforced guarantees for this exact boundary and tool,
// including helper resolution, for the duration of the paired call.
Tool_Host_Check :: struct {
	boundary: Engine_Boundary,
	intent: Tool_Intent,
	tool: Named_Pin,
	network_allowed, post: bool,
	invocation: dd.ID,
}

Tool_Host_Facts :: struct {
	checked: Tool_Host_Check,
	grant: Engine_Grant,
	now: u64,
	consumed, custody, immutable_names, native_identity, effects_enforced: bool,
	keychain: Keychain_Observation,
	prior_app: Submission_Receipt,
	attachment: Attachment,
	verified_mount: Verified_Mount,
	mount: Mount_Observation,
	replacements: Tool_Replacement_Pins,
	embedded_ticket: Named_Pin,
	detach: Detach_Observation,
}

Tool_Host_Observer :: struct {
	data: rawptr,
	current: proc(data: rawptr, check: Tool_Host_Check) -> (Tool_Host_Facts, Engine_Outcome),
}

Tool_Preparation_Input :: struct {
	engine: ^Engine_Input,
	request_bytes, policy_bytes: []u8,
	release_parent: posix.FD,
	installation: Tool_Install_Pins,
	operands: ^Tool_Operand_Pins,
	host: Tool_Host_Observer,
}

// Address-stable single-call owner. Keep the independently retained stage,
// host and operation lease live; the preparation owns its path and pin bytes.
Tool_Preparation :: struct {
	arena: mem.Arena,
	storage: []u8,
	allocator: mem.Allocator,
	active: bool,
	boundary: Engine_Boundary,
	host: Tool_Host_Observer,
	policy: Tool_Policy,
	paths: Tool_Paths,
	authority: Tool_Authority,
	intent: Tool_Intent,
	facts: Tool_Preflight,
	executable: Tool_Open_Route,
	operands: Tool_Held_Operands,
	mounted_fds: Tool_Open_Route,
	expected: Tool_Invocation,
	after: [Tool_Operand_Slot]Tool_Operand_Pin,
	attached_app: dd.Root_ID,
	attached_pins: Held_Tree_Mount_Pins,
}

@(private)
Tool_Open_Route :: struct {
	count: int,
	fd: [1 + MAX_TOOL_PATH / 2]posix.FD,
	stamp: [1 + MAX_TOOL_PATH / 2]Held_File_Stamp,
	pin: Named_Pin,
	limit: u64,
}

@(private)
tool_failure :: proc(primary: dd.Error, cleanup := dd.Error.None) -> Engine_Outcome {
	if cleanup != .None do return {.Unknown, primary, cleanup}
	if primary != .None do return engine_refuse(primary)
	return engine_ok()
}

@(private)
tool_file_error :: proc(err: Held_File_Error) -> dd.Error {
	switch err {
	case .None: return .None
	case .Invalid: return .Invalid
	case .Bounds: return .Bounds
	case .Identity, .Volume: return .Identity
	case .Metadata: return .Metadata
	case .Mismatch: return .Pin
	case .Allocation: return .Allocation
	case .IO, .Cleanup: return .IO
	}
	return .Invalid
}

@(private)
tool_no_acl :: proc(fd: posix.FD) -> Engine_Outcome {
	posix.errno(.NONE)
	acl := tool_acl_get(i32(fd), 0x100) // ACL_TYPE_EXTENDED
	if acl == nil do return tool_failure(.None if posix.errno() == .ENOENT else .IO)
	entry: rawptr
	posix.errno(.NONE)
	status := tool_acl_entry(acl, 0, &entry) // ACL_FIRST_ENTRY
	err := posix.errno()
	primary := dd.Error.None
	if status == 0 {
		primary = .Metadata
	} else if status != -1 || err != .EINVAL || entry != nil {
		primary = .IO
	}
	return tool_failure(primary, .IO if tool_acl_free(acl) != 0 else .None)
}

@(private)
tool_file_failure :: proc(err: Held_File_Error, detail: Held_File_Failure = {}) -> Engine_Outcome {
	if err == .Cleanup do return tool_failure(tool_file_error(detail.primary), .IO)
	return tool_failure(tool_file_error(err))
}

@(private)
tool_c_name :: proc(leaf: string, buffer: ^[256]u8) -> cstring {
	if !engine_leaf(leaf) || len(leaf) >= len(buffer) || leaf == "." || leaf == ".." do return nil
	copy(buffer[:], leaf)
	buffer[len(leaf)] = 0
	return cstring(raw_data(buffer[:]))
}

@(private)
tool_fd_path :: proc(fd: posix.FD, path: ^[MAX_TOOL_PATH + 1]u8) -> string {
	for posix.fcntl(fd, posix.FCNTL_Cmd(50), raw_data(path[:])) < 0 {
		if posix.errno() != .EINTR do return ""
	}
	n := strings.index_byte(string(path[:]), 0)
	if n < 1 do return ""
	return string(path[:n])
}

@(private)
tool_open_at :: proc(parent: posix.FD, name: cstring, directory: bool) -> posix.FD {
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if directory do flags += {.DIRECTORY}
	for {
		fd := posix.openat(parent, name, flags)
		if fd >= 0 || posix.errno() != .EINTR do return fd
	}
}

@(private)
tool_check_edge :: proc(parent, fd: posix.FD, leaf, path: string, stamp: Held_File_Stamp,
	require_dirent_inode := true,
) -> Engine_Outcome {
	name_bytes: [256]u8
	name := tool_c_name(leaf, &name_bytes)
	if name == nil do return tool_failure(.Identity)
	named, status := held_file_at(parent, name)
	if status != .None do return tool_file_failure(status)
	if named != stamp do return tool_failure(.Identity)
	if require_dirent_inode {
		detail: Held_File_Failure
		if exact := held_file_exact_entry(parent, leaf, stamp.id.inode, posix.closedir, &detail); exact != .None {
			return tool_file_failure(exact, detail)
		}
	} else if o := tool_list_exact(parent, nil, leaf); engine_bad(o) {
		return o
	}
	path_bytes: [MAX_TOOL_PATH + 1]u8
	if tool_fd_path(fd, &path_bytes) != path do return tool_failure(.Identity)
	actual, checked := held_file_stat(fd)
	last, named_again := held_file_at(parent, name)
	if checked != .None || named_again != .None || actual != stamp || last != stamp do return tool_failure(.Identity)
	return engine_ok()
}

@(private)
tool_check_route_edge :: proc(parent, fd: posix.FD, leaf, path: string, parent_stamp, stamp: Held_File_Stamp) -> Engine_Outcome {
	// APFS firmlinks can expose the same st_dev on both sides. Only
	// enumeration sees the covered inode. The no-follow named stats, held
	// stat, canonical path and exact listing spelling still have to agree.
	same_device := parent_stamp.id.device == stamp.id.device
	same_filesystem := same_device
	if same_device {
		parent_fs, child_fs: posix.statvfs_t
		for posix.fstatvfs(parent, &parent_fs) != .OK {
			if posix.errno() != .EINTR do return tool_failure(.IO)
		}
		for posix.fstatvfs(fd, &child_fs) != .OK {
			if posix.errno() != .EINTR do return tool_failure(.IO)
		}
		if parent_fs.f_fsid == 0 || child_fs.f_fsid == 0 do return tool_failure(.Identity)
		same_filesystem = parent_fs.f_fsid == child_fs.f_fsid
	}
	return tool_check_edge(parent, fd, leaf, path, stamp, same_filesystem)
}

@(private)
tool_install_mode :: proc(stamp: Held_File_Stamp, directory: bool) -> bool {
	mode := transmute(u16)stamp.mode
	if stamp.uid != 0 || stamp.links == 0 || mode & 0o7022 != 0 do return false
	if directory do return posix.S_ISDIR(stamp.mode) && mode & 0o100 != 0
	return posix.S_ISREG(stamp.mode) && stamp.links == 1 && mode & 0o111 != 0
}

@(private)
tool_route_close :: proc(route: ^Tool_Open_Route) -> dd.Error {
	err := dd.Error.None
	for route.count > 0 {
		route.count -= 1
		if route.fd[route.count] >= 0 && posix.close(route.fd[route.count]) != .OK do err = .IO
	}
	route^ = {}
	return err
}

@(private)
tool_install_open :: proc(route: ^Tool_Open_Route, pin: Named_Pin, developer: string,
	pins: Tool_Install_Pins,
) -> Engine_Outcome {
	if !named_pin_valid(pin) || pins.max_length < 4 || pins.max_length > HELD_SHA256_MAX_BYTES ||
	   (developer != "" && (!tool_under(pin.path, developer) || !root_pin_valid(pins.developer_root))) {
		return tool_failure(.Pin)
	}
	if len(pins.edges) != 1 + strings.count(pin.path, "/") || len(pins.edges) > len(route.fd) {
		return tool_failure(.Pin)
	}
	route.pin, route.limit = pin, pins.max_length
	slash := tool_open_at(-1, "/", true) // absolute openat ignores dirfd
	if slash < 0 do return tool_failure(.IO)
	route.fd[0], route.count = slash, 1
	dev_seen := developer == ""
	for i in 0 ..< len(pins.edges) {
		if i > 0 {
			parent := route.fd[i-1]
			end := tool_component_end(pin.path, i)
			start := strings.last_index_byte(pin.path[:end], '/') + 1
			leaf := pin.path[start:end]
			buffer: [256]u8
			name := tool_c_name(leaf, &buffer)
			if name == nil do return tool_failure(.Bounds)
			named, status := held_file_at(parent, name)
			if status != .None do return tool_file_failure(status)
			directory := i < len(pins.edges)-1
			if named.id != pins.edges[i] || !tool_install_mode(named, directory) do return tool_failure(.Identity)
			fd := tool_open_at(parent, name, directory)
			if fd < 0 do return tool_failure(.IO)
			route.fd[i], route.count = fd, i+1
			if o := tool_check_route_edge(parent, fd, leaf, pin.path[:end], route.stamp[i-1], named); engine_bad(o) {
				return o
			}
			route.stamp[i] = named
			if pin.path[:end] == developer {
				if named.id != pins.developer_root do return tool_failure(.Pin)
				dev_seen = true
			}
		} else {
			stamp, status := held_file_stat(slash)
			if status != .None do return tool_file_failure(status)
			if stamp.id != pins.edges[0] || !tool_install_mode(stamp, true) do return tool_failure(.Identity)
			route.stamp[0] = stamp
		}
	}
	if !dev_seen || route.stamp[route.count-1].id != pin.id do return tool_failure(.Pin)
	_, result := tool_install_measure(route)
	return result
}

@(private)
tool_component_end :: proc(path: string, component: int) -> int {
	remaining := component
	for j in 1 ..< len(path) {
		if path[j] != '/' do continue
		if remaining == 1 do return j
		remaining -= 1
	}
	return len(path)
}

@(private)
tool_install_edges :: proc(route: ^Tool_Open_Route) -> Engine_Outcome {
	if route.count < 2 do return tool_failure(.Identity)
	for i in 0 ..< route.count {
		fd, stamp := route.fd[i], route.stamp[i]
		if acl := tool_no_acl(fd); engine_bad(acl) do return acl
		current, status := held_file_stat(fd)
		if status != .None || current != stamp do return tool_failure(.Identity)
		if i == 0 do continue
		path := route.pin.path[:tool_component_end(route.pin.path, i)]
		leaf := path[strings.last_index_byte(path, '/')+1:]
		if o := tool_check_route_edge(route.fd[i-1], fd, leaf, path, route.stamp[i-1], stamp); engine_bad(o) {
			return o
		}
	}
	return engine_ok()
}

@(private)
tool_install_measure :: proc(route: ^Tool_Open_Route) -> (Named_Pin, Engine_Outcome) {
	if o := tool_install_edges(route); engine_bad(o) do return {}, o
	i := route.count-1
	content, measured := tool_measure_data_fork(route.fd[i], route.stamp[i], route.limit, route.pin.digest)
	if engine_bad(measured) do return {}, measured
	if o := tool_install_edges(route); engine_bad(o) do return {}, o
	actual := Named_Pin{route.pin.path, route.stamp[i].id, content.digest}
	if actual != route.pin do return {}, tool_failure(.Pin)
	return actual, engine_ok()
}

@(private)
tool_measure_data_fork :: proc(fd: posix.FD, expected: Held_File_Stamp, limit: u64, digest: dd.Digest,
) -> (Held_File_Content, Engine_Outcome) {
	length := expected.length
	if length < 4 || u64(length) > limit || limit > HELD_SHA256_MAX_BYTES do return {}, tool_failure(.Bounds)
	before, status := held_file_stat(fd)
	if status != .None do return {}, tool_file_failure(status)
	if before != expected || !posix.S_ISREG(before.mode) do return {}, tool_failure(.Identity)
	// Host code identity verification is independent of this data-fork probe.
	magic: [4]u8
	if err := tool_read_prefix(fd, magic[:]); err != .None do return {}, tool_failure(err)
	switch magic {
	case {0xcf, 0xfa, 0xed, 0xfe}, {0xca, 0xfe, 0xba, 0xbe}, {0xca, 0xfe, 0xba, 0xbf}:
	case: return {}, tool_failure(.Image)
	}
	content, read := held_file_hash(fd, u64(length), nil)
	if read != .None do return {}, tool_file_failure(read)
	after, checked := held_file_stat(fd)
	if checked != .None do return {}, tool_file_failure(checked)
	if after != before do return {}, tool_failure(.Stale)
	if content.digest != digest do return {}, tool_failure(.Pin)
	return content, engine_ok()
}

@(private)
tool_read_prefix :: proc(fd: posix.FD, bytes: []u8) -> dd.Error {
	for offset := 0; offset < len(bytes); {
		n, status := held_file_pread(fd, bytes[offset:], u64(offset))
		if status != .None do return tool_file_error(status)
		if n == 0 do return .Identity
		offset += n
	}
	return .None
}

@(private)
tool_boundary_matches :: proc(b: Engine_Boundary, i: Tool_Intent) -> bool {
	sign := i.action == .Sign
	verify := i.action == .Verify_Signature
	app := i.target == .App
	dmg := i.target == .DMG
	if tool_for(i) == .Invalid do return false
	#partial switch b.step {
	case .Sign_Storage: return sign && i.target == .Storage && b.grant.operation == .Produce
	case .Sign_Cli: return sign && i.target == .CLI && b.grant.operation == .Produce
	case .Sign_Main: return sign && i.target == .Main && b.grant.operation == .Produce
	case .Sign_Outer: return sign && app && b.grant.operation == .Produce
	case .Verify_Storage: return verify && i.target == .Storage && !i.mounted && b.grant.operation == .Produce
	case .Verify_Cli: return verify && i.target == .CLI && !i.mounted && b.grant.operation == .Produce
	case .Verify_Main: return verify && i.target == .Main && !i.mounted && b.grant.operation == .Produce
	case .Verify_Outer: return verify && app && !i.mounted && b.grant.operation == .Produce
	case .App_Zip: return i.action == .Zip && app && b.grant.operation == .Produce
	case .App_Accept: return i.action == .Submit && app && b.grant.operation == .Produce
	case .App_Staple: return i.action == .Staple && app && b.grant.operation == .Produce
	case .App_Ticket: return i.action == .Validate_Ticket && app && !i.mounted && b.grant.operation == .Produce
	case .App_Recheck: return verify && !dmg && !i.mounted && b.grant.operation == .Produce
	case .App_Assess: return i.action == .Assess && app && !i.mounted && b.grant.operation == .Produce
	case .Create_Dmg: return i.action == .Create_Image && dmg && b.grant.operation == .Produce
	case .Sign_Dmg: return sign && dmg && b.grant.operation == .Produce
	case .Verify_Dmg_Signature, .Dmg_Recheck: return verify && dmg && b.grant.operation == .Produce
	case .Dmg_Accept: return i.action == .Submit && dmg && b.grant.operation == .Produce
	case .Dmg_Staple: return i.action == .Staple && dmg && b.grant.operation == .Produce
	case .Dmg_Ticket: return i.action == .Validate_Ticket && dmg && b.grant.operation == .Produce
	case .Dmg_Assess: return i.action == .Assess && dmg && b.grant.operation == .Produce
	case .Verify_Image: return i.action == .Verify_Image && dmg && b.grant.operation == .Produce
	case .Candidate_Image, .Copy_Image:
		op := Engine_Operation.Verify if b.step == .Candidate_Image else .Handoff
		return b.grant.operation == op && dmg && (verify || i.action == .Validate_Ticket ||
			i.action == .Assess || i.action == .Verify_Image)
	case .Attach_Production, .Attach_Candidate, .Attach_Copy:
		op := Engine_Operation.Produce if b.step == .Attach_Production else (.Verify if b.step == .Attach_Candidate else .Handoff)
		return b.grant.operation == op && i.action == .Attach && dmg
	case .Detach_Production, .Detach_Candidate, .Detach_Copy:
		op := Engine_Operation.Produce if b.step == .Detach_Production else (.Verify if b.step == .Detach_Candidate else .Handoff)
		return b.grant.operation == op && i.action == .Detach && dmg
	case .Observe_Production, .Observe_Candidate, .Observe_Copy:
		op := Engine_Operation.Produce if b.step == .Observe_Production else (.Verify if b.step == .Observe_Candidate else .Handoff)
		return b.grant.operation == op && i.mounted && !dmg
	}
	return false
}

@(private)
tool_host_current :: proc(p: ^Tool_Preparation, boundary: Engine_Boundary, earliest, deadline: u64, post := false,
) -> (Tool_Host_Facts, Engine_Outcome) {
	if boundary != p.boundary || p.host.current == nil do return {}, tool_failure(.Authority)
	if now := tool_preflight_clock(4); now == 0 || now < earliest || now >= deadline do return {}, tool_failure(.Timeout)
	effect, possible, required := tool_network(p.intent)
	allowed := possible && effect in p.authority.network
	if required && !allowed do return {}, tool_failure(.Authority)
	check := Tool_Host_Check{boundary, p.intent, p.policy.tools[tool_for(p.intent)], allowed, post, p.expected.id}
	f, result := p.host.current(p.host.data, check)
	if engine_bad(result) do return {}, result
	if f.checked != check || f.grant != boundary.grant || !f.consumed || !f.custody || !f.immutable_names ||
	   !f.native_identity || !f.effects_enforced {
	   return {}, tool_failure(.Authority)
	  }
	now := tool_preflight_clock(4)
	if f.now == 0 || f.now < earliest || now < f.now || now >= deadline do return {}, tool_failure(.Timeout)
	if (p.intent.action == .Sign || p.intent.action == .Submit) && !keychain_current(p.policy.signing, f.keychain) {
		return {}, tool_failure(.Authority)
	}
	return f, engine_ok()
}

@(private)
tool_clone :: proc(s: ^string, allocator: mem.Allocator) -> bool {
	if s^ == "" do return true
	cloned, err := strings.clone(s^, allocator)
	if err != .None do return false
	s^ = cloned
	return true
}

@(private)
tool_snapshot_policy :: proc(p: ^Tool_Preparation) -> bool {
	policy := &p.policy
	a := mem.arena_allocator(&p.arena)
	fields := [?]^string{&policy.identity_ref, &policy.profile_ref, &policy.storage_id, &policy.cli_id,
		&policy.developer_root, &policy.signing.keychain_path, &policy.signing.selector, &policy.signing.profile,
		&policy.signing.team, &p.authority.signing_text, &p.authority.version}
	for field in fields {
		if !tool_clone(field, a) do return false
	}
	for &pin in policy.tools {
		if !tool_clone(&pin.path, a) do return false
	}
	return true
}

@(private)
tool_preflight_release :: proc(p: ^Tool_Preparation, result: Engine_Outcome) -> Engine_Outcome {
	cleanup := result.cleanup
	if destroy_tool_preparation(p) != .None && cleanup == .None do cleanup = .IO
	if cleanup != .None do return tool_failure(result.primary, cleanup)
	return result
}

// Checked cleanup also covers abandonment before execute or engine cleanup.
destroy_tool_preparation :: proc(p: ^Tool_Preparation) -> dd.Error {
	if p == nil || !p.active do return .None
	operands := tool_operands_close(&p.operands)
	route := tool_route_close(&p.executable)
	mounted := tool_route_close(&p.mounted_fds)
	released: mem.Allocator_Error
	if p.storage != nil do released = delete(p.storage, p.allocator)
	p^ = {}
	return .IO if operands != .None || route != .None || mounted != .None || released != .None else .None
}

@(private)
tool_approval_pins :: proc(input: Tool_Preparation_Input, g: Engine_Grant) -> dd.Error {
	if len(input.request_bytes) == 0 || len(input.request_bytes) > IMAGE_APPROVAL_REQUEST_MAX ||
	   len(input.policy_bytes) == 0 || len(input.policy_bytes) > IMAGE_APPROVAL_POLICY_MAX {
		return .Bounds
	}
	if dd.digest_bytes(input.request_bytes) != g.request || dd.digest_bytes(input.policy_bytes) != g.policy {
		return .Pin
	}
	r, read_request := approval_decode(Approval_Request, input.request_bytes)
	if read_request != .None do return read_request
	p, read_policy := approval_decode(Approval_Policy, input.policy_bytes)
	if read_policy != .None do return read_policy
	e := input.engine
	if !approval_request_grant(&r, g.request, g) || !approval_policy_matches(&r, &p) ||
	   r.stage != e.stage^ || r.signing_text != e.signing_text || r.asset != e.asset {
		return .Pin
	}
	path_buffer: [MAX_TOOL_PATH+1]u8
	if tool_fd_path(input.release_parent, &path_buffer) != r.parent.path do return .Identity
	manifest := di.Manifest_Authority{
		request = {.Release, g.request, r.attempt, r.build, r.bundle, r.stage.tree_digest, g.policy,
			r.revision, r.stage.version, r.target, r.stage.build_number},
		policy = {g.policy, p.leaf, .Developer_ID_Application, .None, p.signer, p.team,
			p.identifiers, p.entitlements, p.app_layout, .Embedded},
	}
	tools := Tool_Policy{
		signing = {g.policy, p.keychain, p.keychain_id, p.selector, p.profile, p.team, p.leaf},
		identity_ref = p.identity_ref, profile_ref = p.profile_ref,
		storage_id = p.identifiers[.Storage], cli_id = p.identifiers[.CLI],
		developer_root = p.developer_root, tools = p.tools, timeout = p.timeouts,
	}
	if manifest != e.authority^ || tools != e.policy^ do return .Pin
	return .None
}

// No tool starts here. The owner supplies independently retained pins and
// admission facts. Do not pass a candidate-derived policy or revision.
// A witnessed release parent keeps its original creation scope, relative to
// its containing directory. The current approval independently pins its path
// and identity. A release parent without a witness must prove absence.
prepare_native_tool :: proc(p: ^Tool_Preparation, input: Tool_Preparation_Input,
	boundary: Engine_Boundary, request: Engine_Tool_Request,
) -> (Tool_Preflight, Engine_Outcome) {
	if p == nil || p.active || input.engine == nil || input.engine.stage == nil || input.engine.authority == nil ||
	   input.engine.policy == nil || input.operands == nil ||
	   boundary.grant != input.engine.grant || boundary.grant.namespace != .Release ||
	   !tool_boundary_matches(boundary, request.intent) {
		return {}, tool_failure(.Authority)
	}
	if e := tool_approval_pins(input, boundary.grant); e != .None do return {}, tool_failure(e)
	authority, admission := engine_input(input.engine, boundary.grant.operation)
	if engine_bad(admission) do return {}, admission
	// Fixed policy and operand strings are bounded. Keep the independently
	// retained parent listing in the same allocation without a new count cap.
	fixed :: (len(Tool_Operand_Slot)+24)*(MAX_TOOL_PATH+1)
	per_sibling :: size_of(Tool_Operand_Sibling)+256+mem.DEFAULT_ALIGNMENT
	count := len(input.operands.siblings)
	if count > (max(int)-fixed)/per_sibling do return {}, tool_failure(.Bounds)
	storage, allocated := make([]u8, fixed+count*per_sibling, input.engine.allocator)
	if allocated != .None do return {}, tool_failure(.Allocation)
	p.active, p.storage, p.allocator = true, storage, input.engine.allocator
	mem.arena_init(&p.arena, storage)
	p.boundary, p.authority, p.host, p.intent = boundary, authority, input.host, request.intent
	p.policy = input.engine.policy^
	if !tool_snapshot_policy(p) do return {}, tool_preflight_release(p, tool_failure(.Allocation))

	f, current := tool_host_current(p, boundary, 1, authority.deadline)
	if engine_bad(current) do return {}, tool_preflight_release(p, current)
	tool := tool_for(p.intent)
	developer := p.policy.developer_root if tool == .Stapler || tool == .Notarytool else ""
	pre, o := tool_operands_prepare(p, input, request, f)
	if engine_bad(o) do return {}, tool_preflight_release(p, o)
	if installed := tool_install_open(&p.executable, p.policy.tools[tool], developer, input.installation); engine_bad(installed) {
		return {}, tool_preflight_release(p, installed)
	}
	tool_preflight_random(&pre.invocation_id, size_of(pre.invocation_id))
	latest, refreshed := tool_host_current(p, boundary, f.now, authority.deadline)
	if engine_bad(refreshed) do return {}, tool_preflight_release(p, refreshed)
	if !tool_operand_host_matches(p, latest, false) do return {}, tool_preflight_release(p, tool_failure(.Stale))
	pre.now, pre.tool = latest.now, p.executable.pin
	pre.authority_current, pre.operands_held = true, true
	expected, err := build_tool(&p.policy, p.authority, p.paths, p.intent, pre)
	if err != .None {
		primary := dd.Error.Identity
		if err == .Bounds do primary = .Bounds
		if err == .Timeout do primary = .Timeout
		if err == .Authority || err == .Policy do primary = .Authority
		return {}, tool_preflight_release(p, tool_failure(primary))
	}
	p.facts, p.expected = pre, expected
	return pre, engine_ok()
}

// The paired executor receives an invocation value and borrows its strings
// and the two FDs until destroy.
// Copy invocation backing storage before exposing it to any other caller.
native_prepared_tool :: proc(p: ^Tool_Preparation) -> (Tool_Invocation, posix.FD, posix.FD) {
	if p == nil || !p.active || p.expected.id == {} do return {}, -1, -1
	return p.expected, p.executable.fd[p.executable.count-1], p.operands.nodes[.Work].fd
}

// Call after owner acknowledgements and inside the final spawn check. Post
// uses the original deadline, and is only a forward observation after clean
// child custody. The caller handles stop/containment independently.
recheck_native_tool :: proc(p: ^Tool_Preparation, boundary: Engine_Boundary, post: bool,
) -> (Named_Pin, Keychain_Observation, Engine_Outcome) {
	if p == nil || !p.active || p.expected.id == {} do return {}, {}, tool_failure(.Authority)
	if post do p.after, p.attached_app, p.attached_pins = {}, {}, {}
	f, current := tool_host_current(p, boundary, p.facts.now, p.expected.deadline, post)
	if engine_bad(current) do return {}, {}, current
	if !tool_operand_host_matches(p, f, post) do return {}, {}, tool_failure(.Stale)
	pin, measured := tool_install_measure(&p.executable)
	if engine_bad(measured) do return {}, {}, measured
	if o := tool_operands_recheck(p, f, post); engine_bad(o) do return {}, {}, o
	latest, checked := tool_host_current(p, boundary, f.now, p.expected.deadline, post)
	if engine_bad(checked) {
		if post do p.after, p.attached_app, p.attached_pins = {}, {}, {}
		return {}, {}, checked
	}
	if !tool_operand_host_matches(p, latest, post) || latest.mount != f.mount ||
	   latest.attachment != f.attachment || latest.keychain != f.keychain || latest.replacements != f.replacements ||
	   latest.embedded_ticket != f.embedded_ticket || latest.detach != f.detach {
		if post do p.after, p.attached_app, p.attached_pins = {}, {}, {}
		return {}, {}, tool_failure(.Stale)
	}
	keychain := Keychain_Observation{}
	if p.intent.action == .Sign || p.intent.action == .Submit do keychain.binding = p.policy.signing
	if keychain.binding != {} {
		keychain.unique_developer_id, keychain.trusted_chain = latest.keychain.unique_developer_id, latest.keychain.trusted_chain
		keychain.signing_access, keychain.notary_access = latest.keychain.signing_access, latest.keychain.notary_access
	}
	return pin, keychain, engine_ok()
}

@(private)
tool_operand_mounted :: proc(p: ^Tool_Preparation, h: ^Tool_Held_Operands, f: Tool_Host_Facts,
	after_attach: bool, retain := false,
) -> Engine_Outcome {
	mount := &h.nodes[.Mount]
	work := &h.nodes[.Work]
	buffer: [256]u8
	name := tool_c_name(mount.leaf, &buffer)
	fd := tool_open_at(work.fd, name, true)
	if fd < 0 do return tool_failure(.Identity)
	result := tool_operand_mounted_fd(p, h, f, fd, after_attach)
	if !engine_bad(result) && retain {
		p.mounted_fds.fd[0], p.mounted_fds.count = fd, 1
		return tool_hold_mounted_members(p, h, fd)
	}
	if !engine_bad(result) && p.intent.mounted {
		result = tool_check_mounted_members(p, fd)
	}
	if posix.close(fd) != .OK && result.cleanup == .None do result = tool_failure(result.primary, .IO)
	return result
}

@(private)
tool_operand_mounted_fd :: proc(p: ^Tool_Preparation, h: ^Tool_Held_Operands, f: Tool_Host_Facts,
	fd: posix.FD, after_attach: bool,
) -> Engine_Outcome {
	mount := &h.nodes[.Mount]
	path_bytes: [MAX_TOOL_PATH+1]u8
	stamp, status := held_file_stat(fd)
	if status != .None || stamp.id != f.mount.mounted_root ||
	   stamp.id.device == mount.pin.stat.id.device || tool_fd_path(fd, &path_bytes) != mount.path {
		return tool_failure(.Identity)
	}
	if o := tool_check_edge(h.nodes[.Work].fd, fd, mount.leaf, mount.path, stamp, false); engine_bad(o) do return o
	app_id, pins := h.mount_app, &h.mount_pins
	if after_attach {
		// The mount cannot have local identities before Attach. Its backing
		// image and frozen inventory were pinned independently. This first
		// observation binds the new mount identities to those expectations.
		pins = nil
		app, e := tool_operand_named(fd, dd.BUNDLE_NAME)
		if e != .None do return tool_failure(e)
		app_id = app.id
	}
	b := p.boundary
	tree, failure := observe_native_held_mount_tree(fd, stamp.id, app_id, &h.stage,
		h.layout, h.frozen, {b.grant.run, b.grant.attempt, b.grant.request, pins}, h.allocator)
	observed_pins := tree.mount_pins
	held_tree_destroy(&tree)
	if failure != {} do return tool_failure(failure.primary, failure.cleanup)
	if after_attach do p.attached_app, p.attached_pins = app_id, observed_pins
	return tool_check_edge(h.nodes[.Work].fd, fd, mount.leaf, mount.path, stamp, false)
}


// After successful Attach postflight, pass these pins to the existing mount
// owner for later Observe and Detach. The caller retains the association.
native_prepared_mount_pins :: proc(p: ^Tool_Preparation) -> (dd.Root_ID, Held_Tree_Mount_Pins) {
	if p == nil || !p.active do return {}, {}
	return p.attached_app, p.attached_pins
}

@(private)
tool_hold_mounted_members :: proc(p: ^Tool_Preparation, h: ^Tool_Held_Operands, root: posix.FD) -> Engine_Outcome {
	route := &p.mounted_fds
	route.stamp[0] = held_file_stamp(h.mount_pins.root)
	for slot in Held_Tree_Slot {
		index := int(slot)+1
		route.fd[index] = -1
		route.count = index+1
		want := held_file_stamp(h.mount_pins.members[slot])
		if !root_pin_valid(want.id) do continue
		spec := held_tree_spec(slot)
		parent := root if slot == .App else route.fd[int(spec.parent)+1]
		fd := tool_open_at(parent, spec.leaf, spec.kind == .Directory)
		if fd < 0 do return tool_failure(.Identity)
		route.fd[index], route.stamp[index] = fd, want
	}
	return tool_check_mounted_members(p, root)
}

@(private)
tool_check_mounted_members :: proc(p: ^Tool_Preparation, root: posix.FD) -> Engine_Outcome {
	route := &p.mounted_fds
	current, status := held_file_stat(root)
	original, held_status := held_file_stat(route.fd[0])
	if status != .None || held_status != .None || current != route.stamp[0] || original != current {
		return tool_failure(.Stale)
	}
	for slot in Held_Tree_Slot {
		index := int(slot)+1
		fd := route.fd[index]
		if fd < 0 do continue
		spec := held_tree_spec(slot)
		parent := root if slot == .App else route.fd[int(spec.parent)+1]
		stamp, checked := held_file_stat(fd)
		named, looked := held_file_at(parent, spec.leaf)
		if checked != .None || looked != .None || named != stamp || stamp != route.stamp[index] {
			return tool_failure(.Stale)
		}
	}
	return engine_ok()
}
