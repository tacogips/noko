#+build darwin
package deliverylocal

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"
import dd ".."

// Source and toolchain descriptors borrow the launcher until build returns.
// The source is an exact reviewed export with prepared dependencies. The
// toolchain includes the pinned compiler and libraries, offline SDK and tools.
// The independently supplied digests cover both complete trees.
Build_Inputs :: struct {
	source_fd, toolchain_fd: posix.FD,
	source_id, toolchain_id: dd.Root_ID,
	source_digest, toolchain_digest: dd.Digest,
	revision, soko_revision: [40]u8,
	mode: dd.Build_Mode,
	minimum_build_number: u64,
	allow_test_version: bool,
}

SOKO_BUILD_REVISION :: "2596ef557673c1391ce557dfe8f5ee01d1c991be"
@(private)
ODIN_BUILD_VERSION :: "odin version dev-2026-12"
@(private)
BUILD_TIMEOUT :: 180 * time.Second

@(private)
ROLE_SOURCE :: [dd.Role]string{.App = "odin/cmd/noko-app", .CLI = "odin/cmd/noko", .Storage = "odin/cmd/noko-storage"}
@(private)
ROLE_VET :: [dd.Role]string{
	.App = "-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
	.CLI = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
	.Storage = "-vet-packages:main,storage",
}
@(private)
DEP_PATHS :: [?]string{
	"vendor/emaki", "vendor/hako/.raven/libhako_sqlite.a", "vendor/odin-http-client/.raven/tls", "vendor/soko",
}
@(private)
DEP_KINDS :: [?]u16{DIR_MODE, FILE_MODE, DIR_MODE, DIR_MODE}

// Launcher-provided input authority is separate from the per-operation grant.
workspace_build_inputs :: proc(workspace: ^Workspace, inputs: Build_Inputs) -> dd.Error {
	if workspace == nil || !directory_current(&workspace.directory) do return .Identity
	if inputs.mode != .Check && inputs.mode != .Release do return .Authority
	revision, soko := inputs.revision, inputs.soko_revision
	if !valid_revision(string(revision[:])) || string(soko[:]) != SOKO_BUILD_REVISION ||
		inputs.source_digest == {} || inputs.toolchain_digest == {} || inputs.minimum_build_number == 0 ||
		(inputs.allow_test_version && inputs.mode != .Check) {return .Authority}
	workspace.inputs = inputs
	return .None
}

@(private)
has_pinned_version :: proc(output: string) -> bool {
	if !strings.has_prefix(output, ODIN_BUILD_VERSION) || len(output) <= len(ODIN_BUILD_VERSION) ||
		output[len(output)-1] != '\n' {return false}
	switch output[len(ODIN_BUILD_VERSION)] {
	case '\n': return len(output) == len(ODIN_BUILD_VERSION)+1
	case ':', ' ': return strings.index_byte(output[:len(output)-1], '\n') < 0
	case '-':
		nightly :: "-nightly"
		tail := output[len(ODIN_BUILD_VERSION):len(output)-1]
		if !strings.has_prefix(tail, nightly) do return false
		tail = tail[len(nightly):]
		if len(tail) == 0 do return true
		if len(tail) < 8 || len(tail) > 41 || tail[0] != ':' do return false
		for i in 1..<len(tail) {
			b := tail[i]
			if !(b >= '0' && b <= '9') && !(b >= 'a' && b <= 'f') do return false
		}
		return true
	case: return false
	}
}

@(private)
has_invoked_compiler_version :: proc(output, executable: string) -> bool {
	if has_pinned_version(output) do return true
	if !strings.has_prefix(executable, "/") || !strings.has_suffix(executable, "/odin") ||
		strings.index_byte(executable, 0) >= 0 || strings.index_byte(executable, '\n') >= 0 ||
		!strings.has_prefix(output, executable) {return false}
	return has_pinned_version(output[len(executable)-len("odin"):])
}

@(private)
input_versions :: proc(source: ^Directory, request: dd.Build_Request, allow_test_version: bool) -> dd.Error {
	bytes, err := read_leaf(source.fd, "VERSION", 0, dd.MAX_VERSION_BYTES+1, context.allocator)
	if err != .None do return err
	defer delete(bytes)
	version := strings.trim_suffix(string(bytes), "\n")
	if version_core(version) == "" || (!allow_test_version && version != request.version) do return .Version
	return .None
}

@(private)
verify_inputs :: proc(workspace: ^Workspace, source, compiler: ^Directory, inputs: ^Build_Inputs) -> dd.Error {
	if !directory_current(source) || !directory_current(compiler) do return .Stale
	src, err := snapshot_tree(workspace, source.fd, source.length)
	if err != .None do return err
	tlc, tool_error := snapshot_tree(workspace, compiler.fd, compiler.length)
	if tool_error != .None do return tool_error
	if src != inputs.source_digest || tlc != inputs.toolchain_digest ||
		!directory_current(source) || !directory_current(compiler) {return .Stale}
	return .None
}

// Build exactly three products using the granted offline inputs. All children
// are foreground and joined before the operation returns. A successful pin is
// independent of the candidate directory and must be carried to stage.
build :: proc(workspace: ^Workspace, request: dd.Build_Request) -> (dd.Build_Pin, dd.Outcome) {
	if version_core(request.version) == "" || request.build_number == 0 do return {}, refusal(.Version)
	if workspace == nil || workspace.inputs.mode == .Invalid || workspace.authority.consume == nil do return {}, refusal(.Authority)
	when ODIN_ARCH != .arm64 {
		return {}, refusal(.Unsupported)
	} else {
		lock, locked := work_lock(workspace)
		if locked != .None do return {}, refusal(locked)
		pin, outcome := build_locked(workspace, lock, request)
		closed := close_fd(lock)
		if closed != .None {
			failed_id := pin.generation if pin.generation != {} else outcome.transaction
			return {}, operation_outcome(failed_id, outcome.primary, closed, outcome.publication == .Committed)
		}
		return pin, outcome
	}
}

@(private)
build_locked :: proc(workspace: ^Workspace, parent: posix.FD, request: dd.Build_Request) -> (dd.Build_Pin, dd.Outcome) {
	inputs := &workspace.inputs
	if request.build_number < inputs.minimum_build_number do return {}, refusal(.Stale)
	src, source_error := directory_open(inputs.source_fd, inputs.source_id)
	if source_error != .None do return {}, refusal(source_error)
	tc, tool_error := directory_open(inputs.toolchain_fd, inputs.toolchain_id)
	if tool_error != .None {
		outcome := refusal(tool_error)
		outcome.cleanup = directory_close(&src)
		return {}, outcome
	}
	ws := &workspace.directory
	pin: dd.Build_Pin
	outcome := refusal(.Identity)
	if disjoint(string(src.path[:src.length]), string(tc.path[:tc.length])) &&
		disjoint(string(src.path[:src.length]), string(ws.path[:ws.length])) &&
		disjoint(string(tc.path[:tc.length]), string(ws.path[:ws.length])) {
		pin, outcome = build_prepared(workspace, parent, &src, &tc, request)
	}
	a, b := directory_close(&src), directory_close(&tc)
	closed := first_error(a, b)
	if closed != .None {
		failed_id := pin.generation if pin.generation != {} else outcome.transaction
		return {}, operation_outcome(failed_id, outcome.primary, closed, outcome.publication == .Committed)
	}
	return pin, outcome
}

@(private)
build_prepared :: proc(workspace: ^Workspace, parent: posix.FD, source, toolchain: ^Directory, request: dd.Build_Request) -> (dd.Build_Pin, dd.Outcome) {
	inputs := &workspace.inputs
	err := verify_inputs(workspace, source, toolchain, inputs)
	if err != .None do return {}, refusal(err)
	err = input_versions(source, request, inputs.allow_test_version)
	if err != .None do return {}, refusal(err)
	deps: [len(DEPENDENCIES)]dd.Dependency
	for name, i in DEPENDENCIES {
		paths, kinds := DEP_PATHS, DEP_KINDS
		digest, dep_error := input_component(workspace, source, paths[i], kinds[i])
		if dep_error != .None do return {}, refusal(dep_error)
		deps[i] = {name, digest}
	}
	support_dirs := [?]string{"base", "core", "sdk", "bin"}
	for support in support_dirs {
		node, opened := open_input_path(toolchain, support, DIR_MODE)
		if opened != .None do return {}, refusal(opened)
		if close_fd(node.fd) != .None do return {}, refusal(.IO)
	}
	err = consume_workspace(workspace, {verb = .Build, build_request = request})
	if err != .None do return {}, refusal(err)

	id := fresh_id()
	if id == {} do return {}, refusal(.IO)
	pending_name, final_name: [64]u8
	pending, final := pin_name(".build-", id, &pending_name), pin_name("build-", id, &final_name)
	box_id: dd.Root_ID
	box, created := create_dir(parent, pending, &box_id)
	if created != .None do return {}, operation_outcome(id, created, .None, false)

	build := dd.Build{
		version = request.version, build_number = request.build_number, revision = string(inputs.revision[:]),
		source = inputs.source_digest, compiler = inputs.toolchain_digest,
		mode = inputs.mode, target = TARGET, dependencies = deps[:],
	}
	bytes: [8192]u8
	owned: [dd.Role]dd.Root_ID
	record, primary, cleanup := build_products(workspace, source, toolchain, box, &build, id, &owned, bytes[:])
	err = primary
	receipt_id: dd.Root_ID
	if err == .None && cleanup == .None do err = verify_inputs(workspace, source, toolchain, inputs)
	if err == .None && cleanup == .None do err = verify_build_outputs(box.fd, record, id, &owned)
	if err == .None && cleanup == .None do err = write_leaf(box.fd, BUILD_RECORD, 0o600, record, &receipt_id)
	names := BUILD_NAMES
	if err == .None && cleanup == .None do err = exact_names(box.fd, names[:])
	if err == .None && cleanup == .None do err = sync_fd(box.fd)
	if err == .None && cleanup == .None {
		if _, _, refreshed := workspace_descriptor(workspace); refreshed != .None do err = .Recovery_Required
	}
	if err == .None && cancelled(workspace) do err = .Cancelled
	moved := false
	if err == .None && cleanup == .None do moved, err = publish_generation(parent, pending, final, box)
	if !moved && err != .Recovery_Required && cleanup == .None do cleanup = cleanup_build(box, &owned, receipt_id)
	cleanup = first_error(cleanup, close_fd(box.fd))
	if !moved && err != .Recovery_Required && cleanup == .None do cleanup = remove_known(parent, pending, DIR_MODE, box_id)
	outcome := operation_outcome(id, err, cleanup, moved)
	if outcome.publication != .Committed do return {}, outcome
	return dd.Build_Pin{generation = id, digest = hash_bytes(record)}, outcome
}

@(private)
build_products :: proc(workspace: ^Workspace, source, toolchain: ^Directory, box: Node, build: ^dd.Build, id: dd.ID, owned: ^[dd.Role]dd.Root_ID, buffer: []u8) -> ([]u8, dd.Error, dd.Error) {
	parent := workspace.directory.fd
	scratch_name: [64]u8
	scratch_leaf := pin_name(".build-home-", id, &scratch_name)
	scratch_id: dd.Root_ID
	scratch, err := create_dir(parent, scratch_leaf, &scratch_id)
	if err != .None do return nil, err, .None
	record, primary, cleanup := compile_products(workspace, source, toolchain, box, scratch.fd, build, id, owned, buffer)
	cleanup = first_error(cleanup, finish_node(parent, scratch_leaf, scratch, false, .None))
	if cleanup == .None && primary != .Recovery_Required do cleanup = remove_known(parent, scratch_leaf, DIR_MODE, scratch_id)
	return record, primary, cleanup
}

@(private)
compile_products :: proc(workspace: ^Workspace, source, toolchain: ^Directory, box: Node, scratch: posix.FD, build: ^dd.Build, id: dd.ID, owned: ^[dd.Role]dd.Root_ID, buffer: []u8) -> ([]u8, dd.Error, dd.Error) {
	path_slots: [3][PATH_CAP]u8
	exe := join_path(toolchain.fd, "odin", &path_slots[0])
	sdk := join_path(toolchain.fd, "sdk", &path_slots[1])
	bin := join_path(toolchain.fd, "bin", &path_slots[2])
	if exe == "" || sdk == "" || bin == "" do return nil, .Bounds, .None
	tool, opened := open_node(toolchain.fd, "odin", FILE_MODE, 0o755)
	if opened != .None do return nil, opened, .None
	record, err, cleanup := compiler_invocations(workspace, source, toolchain, tool, box, scratch, build, id, owned, buffer, exe, sdk, bin)
	return record, err, first_error(cleanup, finish_node(toolchain.fd, "odin", tool, true, .None))
}

@(private)
compiler_invocations :: proc(workspace: ^Workspace, source, toolchain: ^Directory, tool, box: Node,
                              scratch: posix.FD, build: ^dd.Build, id: dd.ID, owned: ^[dd.Role]dd.Root_ID,
                              buffer: []u8, exe, sdk, bin: string) -> ([]u8, dd.Error, dd.Error) {
	prefixes := [?]string{"HOME=", "TMPDIR=", "TMP=", "TEMP=", "XDG_CACHE_HOME=", "XDG_CONFIG_HOME=", "XDG_DATA_HOME=", "XDG_STATE_HOME="}
	env: [len(prefixes)+5]string
	env_slots: [len(prefixes)+3][PATH_CAP+64]u8
	for prefix, i in prefixes {
		env[i] = probe_env(scratch, prefix, &env_slots[i])
		if env[i] == "" do return nil, .Identity, .None
	}
	n := len(prefixes)
	env[n] = fmt.bprintf(env_slots[n][:], "ODIN_ROOT=%s", string(toolchain.path[:toolchain.length]))
	env[n+1] = fmt.bprintf(env_slots[n+1][:], "SDKROOT=%s", sdk)
	env[n+2] = fmt.bprintf(env_slots[n+2][:], "PATH=%s:/usr/bin:/bin", bin)
	env[n+3] = "MACOSX_DEPLOYMENT_TARGET=14.0"
	env[n+4] = "LC_ALL=C"

	capture, allocation := new(Child_Streams)
	if allocation != nil do return nil, .Allocation, .None
	defer free(capture)
	version_args := [?]string{exe, "version"}
	err, cleanup := run_child(workspace, exe, version_args[:], env[:], scratch, nil, PROBE_TIMEOUT, capture)
	if err != .None || cleanup != .None do return nil, err, cleanup
	if capture.code != 0 || capture.nerr != 0 ||
		!has_invoked_compiler_version(string(capture.out[:capture.nout]), exe) {return nil, .Unsupported, .None}

	leaves, entries, vet := ROLE_LEAF, ROLE_SOURCE, ROLE_VET
	recorded := build^
	argvs: [dd.Role][MAX_ARGS]string
	out_flags: [dd.Role][PATH_CAP+64]u8
	version_flag: [dd.MAX_VERSION_BYTES+24]u8
	for role in dd.Role {
		if !directory_current(source) || !directory_current(toolchain) ||
			!node_still_named(toolchain.fd, "odin", tool, true) {return nil, .Stale, .None}
		path: [PATH_CAP]u8
		output := join_path(box.fd, leaves[role], &path)
		if output == "" do return nil, .Bounds, .None
		flags := [?]string{exe, "build", entries[role], "-target:darwin_arm64", "-minimum-os-version:14.0", "-thread-count:1",
			"-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
			"-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", vet[role],
			"-o:speed" if build.mode == .Release else "-o:none", fmt.bprintf(out_flags[role][:], "-out:%s", output)}
		copy(argvs[role][:], flags[:])
		count := len(flags)
		if role == .CLI {
			argvs[role][count] = fmt.bprintf(version_flag[:], "-define:NOKO_VERSION=%s", build.version)
			count += 1
		}
		recorded.arguments[role] = argvs[role][:count]
		leaf_buf: [256]u8
		leaf := leaf_c(leaves[role], &leaf_buf)
		stat: posix.stat_t
		if posix.fstatat(box.fd, leaf, &stat, {.SYMLINK_NOFOLLOW}) == .OK ||
			posix.errno() != .ENOENT {return nil, .Recovery_Required, .None}
		err, cleanup = run_child(workspace, exe, recorded.arguments[role], env[:], source.fd, nil, BUILD_TIMEOUT, capture)
		m, sealed := seal_build_output(box.fd, leaf, role, &owned[role])
		if err != .None || cleanup != .None do return nil, err, cleanup
		if capture.code != 0 do return nil, .IO, .None
		if sealed != .None do return nil, sealed, .None
		recorded.members[role] = m
	}
	record := write_build_record(buffer, id, &recorded)
	if record == nil do return nil, .Record, .None
	return record, .None, .None
}

@(private)
seal_build_output :: proc(dir: posix.FD, leaf: cstring, role: dd.Role, owned: ^dd.Root_ID) -> (dd.Member, dd.Error) {
	node, opened := open_node(dir, leaf, FILE_MODE, 0)
	if opened != .None do return {}, opened
	owned^ = identity(node.stat)
	bytes, err := read_node(node, dd.MAX_IMAGE_BYTES, context.allocator)
	defer delete(bytes)
	if err == .None && !valid_image(bytes) do err = .Image
	if err == .None && posix.fchmod(node.fd, file_mode(0o755)) != .OK do err = .IO
	if err == .None do err = sync_fd(node.fd)
	if err == .None do err = readback(node.fd, bytes)
	err = finish_node(dir, leaf, node, false, err)
	if err != .None do return {}, err
	leaves := ROLE_LEAF
	return {name = leaves[role], kind = .Executable, role = role, mode = 0o755, length = u64(len(bytes)), digest = hash_bytes(bytes)}, .None
}

@(private)
cleanup_build :: proc(box: Node, owned: ^[dd.Role]dd.Root_ID, receipt: dd.Root_ID) -> dd.Error {
	leaves := ROLE_LEAF
	items: [4]Owned_Leaf
	for id, role in owned^ do items[int(role)] = {leaves[role], FILE_MODE, id}
	items[3] = {BUILD_RECORD, FILE_MODE, receipt}
	if err := verify_owned_children(box.fd, items[:]); err != .None do return err
	for item in items {
		buffer: [256]u8
		if err := remove_known(box.fd, leaf_c(item.leaf, &buffer), item.kind, item.id); err != .None do return err
	}
	return .None
}

@(private)
verify_build_outputs :: proc(box: posix.FD, record: []u8, id: dd.ID, owned: ^[dd.Role]dd.Root_ID) -> dd.Error {
	b, err := parse_build_record(record, {generation = id, digest = hash_bytes(record)})
	if err != .None do return err
	for member, role in b.members {
		buf: [256]u8
		leaf := leaf_c(member.name, &buf)
		node, opened := open_node(box, leaf, FILE_MODE, 0o755)
		if opened != .None do return opened
		if identity(node.stat) != owned[role] {
			return finish_node(box, leaf, node, true, .Recovery_Required)
		}
		bytes, read_error := read_node(node, int(member.length), context.allocator)
		if read_error == .None && (u64(len(bytes)) != member.length || hash_bytes(bytes) != member.digest) do read_error = .Pin
		delete(bytes)
		err = finish_node(box, leaf, node, true, read_error)
		if err != .None do return err
	}
	return .None
}
