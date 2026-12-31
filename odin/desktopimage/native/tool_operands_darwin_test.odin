#+test

#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"
import "core:testing"
import di ".."
import dd "../../desktopdelivery"

PREFLIGHT_TEST_DIGEST :: dd.Digest{
	0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
	0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
}
PREFLIGHT_TEST_SET :: "candidate-01000000000000000000000000000000"
PREFLIGHT_TEST_WORK :: "work-02000000000000000000000000000000"
PREFLIGHT_TEST_DMG :: "noko-app-1.2.3-darwin-arm64.dmg"
PREFLIGHT_TEST_PARENT :: "release"

Preflight_Test_Files :: struct {
	tmp, canonical: [1024]u8,
	directory_created: bool,
	container: posix.FD,
	fd: [Tool_Operand_Slot]posix.FD,
	approval: [8192]u8,
	approval_len: int,
	paths: [2][1024]u8,
	policy: Tool_Policy,
	authority: di.Manifest_Authority,
	stage: dd.Bundle,
	engine: Engine_Input,
	pins: Tool_Operand_Pins,
}

preflight_test_scope_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if scope == (cast(^Held_Metadata_Scope)data)^ else .Authority
}

preflight_test_create :: proc(t: ^testing.T, f: ^Preflight_Test_Files, slot, parent: Tool_Operand_Slot,
	leaf: string, kind: Held_Metadata_Kind,
) -> bool {
	g := f.engine.grant
	root, err := held_file_stat(f.fd[parent])
	if !testing.expect_value(t, err, .None) do return false
	scope := Held_Metadata_Scope{g.run, g.attempt, g.request, root.id, root.id, leaf, kind}
	// lifetime: the caller owns the fixture directory and the synchronous
	// capture call borrows this exact scope.
	fd, pin, failure := held_metadata_capture_create(f.fd[parent], f.fd[parent], scope, {&scope, preflight_test_scope_current})
	f.fd[slot] = fd
	if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) || !testing.expect(t, fd >= 0) do return false
	f.pins.nodes[slot].creation = pin
	if kind == .Directory do return true
	bytes := [3]u8{'a', 'b', 'c'}
	if !testing.expect_value(t, posix.write(fd, raw_data(bytes[:]), 3), 3) do return false
	request := Held_File_Request{
		parent_id = root.id, mode = 0o600, uid = posix.geteuid(), leaf = leaf, max_length = 3,
		expected = Held_File_Content{3, PREFLIGHT_TEST_DIGEST}, metadata_scope = scope,
		metadata_policy = .Creation_Pin, creation_pin = &pin, ticket = {mode = .No_Ticket},
	}
	obs, result := observe_held_file(f.fd[parent], fd, request, context.allocator)
	if !testing.expect_value(t, result, .None) do return false
	f.pins.nodes[slot].file = obs.pin
	return testing.expect_value(t, destroy_held_file(&obs), .None)
}

preflight_test_path :: proc(out: ^[1024]u8, parts: []string) -> string {
	n := 0
	for part in parts {
		if len(part) >= len(out)-n do return ""
		n += copy(out[n:], part)
	}
	return string(out[:n])
}

preflight_test_files_init :: proc(t: ^testing.T, f: ^Preflight_Test_Files) -> bool {
	f.container = -1
	for &fd in f.fd do fd = -1
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Require coordinator private TMPDIR") do return false
	if !testing.expect(t, preflight_test_path(&f.tmp, {string(base), "/noko tool checks.XXXXXXXX"}) != "") do return false
	dir := posix.mkdtemp(raw_data(f.tmp[:]))
	if !testing.expect(t, dir != nil) do return false
	f.directory_created = true
	f.container = posix.open(dir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, f.container >= 0) do return false
	container, container_err := held_file_stat(f.container)
	if !testing.expect_value(t, container_err, .None) do return false
	// The approval request names the release inode, so its digest can only
	// be computed after creation. Use a distinct, pre-existing fixture lease.
	creation_scope := Held_Metadata_Scope{
		run = {0 = 91}, attempt = {0 = 92}, request = {0 = 93},
		root = container.id, parent = container.id, slot = PREFLIGHT_TEST_PARENT, kind = .Directory,
	}
	release_fd, pin, created := held_metadata_capture_create(f.container, f.container, creation_scope,
		{&creation_scope, preflight_test_scope_current})
	f.fd[.Parent] = release_fd
	if !testing.expect_value(t, created, Held_Metadata_Create_Failure{}) do return false
	if !testing.expect(t, f.fd[.Parent] >= 0) do return false
	f.pins.parent_creation_scope = creation_scope
	f.pins.nodes[.Parent].creation = pin
	// Read the kernel spelling independently of the production route walker.
	if !testing.expect(t, posix.fcntl(f.fd[.Parent], posix.FCNTL_Cmd(50), raw_data(f.canonical[:])) >= 0) do return false
	parent_path := string(cstring(raw_data(f.canonical[:])))
	parent, stat_err := held_file_stat(f.fd[.Parent])
	if !testing.expect_value(t, stat_err, .None) do return false
	// Reuse the reviewed independent wire vectors as input bytes. These
	// controls vary the actual local roots, clocks and operand bytes.
	r, re := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	p, pe := approval_decode(Approval_Policy, transmute([]u8)string(approval_vector_policy))
	if !testing.expect_value(t, re, .None) || !testing.expect_value(t, pe, .None) do return false
	r.parent = {id = parent.id, path = parent_path}
	r.attempt = {0 = 1}
	r.overall_deadline = max(u64)
	n, encoded := approval_encode(f.approval[:], r)
	if !testing.expect_value(t, encoded, .None) do return false
	f.approval_len = n
	g := Engine_Grant{
		operation = .Verify, namespace = .Release, caller = {0 = 3}, run = r.run, nonce = {0 = 2}, attempt = r.attempt,
		request = dd.digest_bytes(f.approval[:n]), policy = r.policy, manifest = {0 = 4},
		parent = parent.id, deadline = r.overall_deadline,
	}
	f.stage = r.stage
	f.authority = {
		request = {.Release, g.request, r.attempt, r.build, r.bundle, r.stage.tree_digest, g.policy,
			r.revision, r.stage.version, r.target, r.stage.build_number},
		policy = {g.policy, p.leaf, .Developer_ID_Application, .None, p.signer, p.team,
			p.identifiers, p.entitlements, p.app_layout, .Embedded},
	}
	f.policy = {
		signing = {g.policy, p.keychain, p.keychain_id, p.selector, p.profile, p.team, p.leaf},
		identity_ref = p.identity_ref, profile_ref = p.profile_ref, storage_id = p.identifiers[.Storage],
		cli_id = p.identifiers[.CLI], developer_root = p.developer_root, tools = p.tools, timeout = p.timeouts,
	}
	if !testing.expect_value(t, r.asset, PREFLIGHT_TEST_DMG) do return false
	f.engine = {
		grant = g, authority = &f.authority, stage = &f.stage, policy = &f.policy,
		signing_text = r.signing_text, asset = r.asset, allocator = context.allocator,
		paths = {
			dmg = preflight_test_path(&f.paths[0], {parent_path, "/", PREFLIGHT_TEST_SET, "/", PREFLIGHT_TEST_DMG}),
			mountpoint = preflight_test_path(&f.paths[1], {parent_path, "/", PREFLIGHT_TEST_WORK, "/mount"}),
		},
	}
	if !preflight_test_create(t, f, .Set, .Parent, PREFLIGHT_TEST_SET, .Directory) ||
	   !preflight_test_create(t, f, .Work, .Parent, PREFLIGHT_TEST_WORK, .Directory) ||
	   !preflight_test_create(t, f, .Mount, .Work, "mount", .Directory) ||
	   !preflight_test_create(t, f, .DMG, .Set, PREFLIGHT_TEST_DMG, .File) ||
	   !preflight_test_create(t, f, .Checksum, .Set, PREFLIGHT_TEST_DMG + ".sha256", .File) ||
	   !preflight_test_create(t, f, .Manifest, .Set, "image.record", .File) {
		return false
	}
	for fd, slot in f.fd {
		if fd < 0 do continue
		stamp, err := held_file_stat(fd)
		if !testing.expect_value(t, err, .None) do return false
		f.pins.nodes[slot].stat = stamp
	}
	f.pins.underlying_mount = -1
	return true
}

preflight_test_files_destroy :: proc(t: ^testing.T, f: ^Preflight_Test_Files) {
	for fd, slot in f.fd {
		if slot == .Parent || slot == .Set || slot == .Work || fd < 0 do continue
		testing.expect_value(t, posix.close(fd), posix.result.OK)
	}
	if f.fd[.Set] >= 0 {
		for name in ([?]cstring{PREFLIGHT_TEST_DMG, "Noko-app-1.2.3-darwin-arm64.dmg", "old.dmg",
			PREFLIGHT_TEST_DMG + ".sha256", "image.record"}) {
			if posix.unlinkat(f.fd[.Set], name, {}) != .OK do testing.expect_value(t, posix.errno(), .ENOENT)
		}
		testing.expect_value(t, posix.close(f.fd[.Set]), posix.result.OK)
		testing.expect_value(t, posix.unlinkat(f.fd[.Parent], PREFLIGHT_TEST_SET, {.REMOVEDIR}), posix.result.OK)
	}
	if f.fd[.Work] >= 0 {
		if posix.unlinkat(f.fd[.Work], "archive.zip", {}) != .OK do testing.expect_value(t, posix.errno(), .ENOENT)
		if posix.unlinkat(f.fd[.Work], "mount", {.REMOVEDIR}) != .OK do testing.expect_value(t, posix.errno(), .ENOENT)
		testing.expect_value(t, posix.close(f.fd[.Work]), posix.result.OK)
		testing.expect_value(t, posix.unlinkat(f.fd[.Parent], PREFLIGHT_TEST_WORK, {.REMOVEDIR}), posix.result.OK)
	}
	if f.fd[.Parent] >= 0 do testing.expect_value(t, posix.close(f.fd[.Parent]), posix.result.OK)
	if f.container >= 0 {
		if posix.unlinkat(f.container, PREFLIGHT_TEST_PARENT, {.REMOVEDIR}) != .OK {
			testing.expect_value(t, posix.errno(), .ENOENT)
		}
		testing.expect_value(t, posix.close(f.container), posix.result.OK)
	}
	if f.directory_created do testing.expect_value(t, posix.rmdir(cstring(raw_data(f.tmp[:]))), posix.result.OK)
}

preflight_test_inputs :: proc(f: ^Preflight_Test_Files) -> (Tool_Preparation_Input, Engine_Boundary, Engine_Tool_Request) {
	return {
		engine = &f.engine, request_bytes = f.approval[:f.approval_len],
		policy_bytes = transmute([]u8)string(approval_vector_policy),
		release_parent = f.fd[.Parent], operands = &f.pins,
	}, {f.engine.grant, .Candidate_Image}, {paths = f.engine.paths, intent = {.Validate_Ticket, .DMG, false}}
}

@(test)
native_tool_operand_rechecks_reject_revision_and_membership_drift :: proc(t: ^testing.T) {
	for fault in ([?]enum{Unchanged, In_Place, Same_Bytes_Replacement, Output}{.Unchanged, .In_Place, .Same_Bytes_Replacement, .Output}) {
		f: Preflight_Test_Files
		ready := preflight_test_files_init(t, &f)
		defer preflight_test_files_destroy(t, &f)
		if !ready do return
		input, b, r := preflight_test_inputs(&f)
		p := Tool_Preparation{active = true, boundary = b, intent = r.intent}
		scratch: [48*1024]u8
		mem.arena_init(&p.arena, scratch[:])
		defer testing.expect_value(t, destroy_tool_preparation(&p), .None)
		_, prepared := tool_operands_prepare(&p, input, r, {})
		if !testing.expectf(t, prepared == engine_ok(), "%v operand preparation returned %v", fault, prepared) do return
		fd := p.operands.nodes[.DMG].fd
		cwd := p.operands.nodes[.Work].fd
		testing.expect(t, fd >= 0 && cwd >= 0)
		// Rechecks retain the admitted creation scope even if the caller reuses
		// its input storage. The original proof must survive both passes.
		f.pins.parent_creation_scope = {}
		f.pins.nodes[.Parent].creation = {}
		if !testing.expect_value(t, tool_operands_recheck(&p, {}, false), engine_ok()) do return
		switch fault {
		case .Unchanged:
			testing.expect_value(t, tool_operands_recheck(&p, {}, true), engine_ok())
		case .In_Place:
			bytes := [3]u8{'x', 'y', 'z'}
			if !testing.expect_value(t, posix.pwrite(f.fd[.DMG], raw_data(bytes[:]), 3, 0), 3) do return
		case .Same_Bytes_Replacement:
			d := f.fd[.Set]
			if !testing.expect_value(t, posix.renameat(d, PREFLIGHT_TEST_DMG, d, "old.dmg"), posix.result.OK) do return
			new := posix.openat(d, PREFLIGHT_TEST_DMG, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
			if !testing.expect(t, new >= 0) do return
			bytes := [3]u8{'a', 'b', 'c'}
			written := posix.write(new, raw_data(bytes[:]), 3)
			closed := posix.close(new)
			if !testing.expect_value(t, written, 3) || !testing.expect_value(t, closed, posix.result.OK) ||
			   !testing.expect_value(t, posix.unlinkat(d, "old.dmg", {}), posix.result.OK) {
				return
			}
		case .Output:
			new := posix.openat(f.fd[.Work], "archive.zip", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
			if !testing.expect(t, new >= 0) do return
			if !testing.expect_value(t, posix.close(new), posix.result.OK) do return
		}
		if fault != .Unchanged {
			testing.expect(t, engine_bad(tool_operands_recheck(&p, {}, false)))
			testing.expect(t, engine_bad(tool_operands_recheck(&p, {}, true)))
		}
		testing.expect_value(t, destroy_tool_preparation(&p), .None)
		testing.expect_value(t, posix.fcntl(fd, .GETFD), -1)
		testing.expect_value(t, posix.fcntl(cwd, .GETFD), -1)
	}
}

@(test)
native_tool_operand_fixed_leaves_and_action_changes :: proc(t: ^testing.T) {
	for op in ([?]Engine_Operation{.Produce, .Verify, .Handoff}) {
		held: Tool_Held_Operands
		scratch: [8192]u8
		arena: mem.Arena
		mem.arena_init(&arena, scratch[:])
		result := tool_operand_paths(&held, {operation = op, attempt = {0 = 1}, nonce = {0 = 2}}, "/offline parent",
			PREFLIGHT_TEST_DMG, mem.arena_allocator(&arena))
		testing.expect_value(t, result, .None)
		base := "/offline parent/" + PREFLIGHT_TEST_SET
		if op == .Handoff do base = "/offline parent/copy-01000000000000000000000000000000"
		testing.expect(t, tool_child(held.nodes[.DMG].path, base, PREFLIGHT_TEST_DMG))
		testing.expect(t, tool_child(held.nodes[.Source].path, base, "SOURCE"))
		testing.expect_value(t, held.nodes[.Storage].scope_slot, "SOURCE/Noko.app/Contents/MacOS/noko-storage")
		testing.expect_value(t, held.nodes[.Mount].path, "/offline parent/" + PREFLIGHT_TEST_WORK + "/mount")
	}
	controls := [?]struct{intent: Tool_Intent, expected: bit_set[Tool_Operand_Slot]}{
		{{.Sign, .Storage, false}, {.Storage}}, {{.Sign, .CLI, false}, {.CLI}},
		{{.Sign, .Main, false}, {.Main}}, {{.Sign, .App, false}, {.Main, .Signature, .Seal}},
		{{.Sign, .DMG, false}, {.DMG}}, {{.Staple, .DMG, false}, {.DMG}},
		{{.Staple, .App, false}, {.Ticket}}, {{.Zip, .App, false}, {.ZIP}},
		{{.Create_Image, .DMG, false}, {.DMG}}, {{.Submit, .App, false}, {}},
		{{.Submit, .DMG, false}, {}}, {{.Attach, .DMG, false}, {}}, {{.Detach, .DMG, false}, {}},
		{{.Verify_Signature, .Storage, true}, {}}, {{.Validate_Ticket, .App, true}, {}},
		{{.Assess, .DMG, false}, {}}, {{.Verify_Image, .DMG, false}, {}},
	}
	for row in controls {
		for slot in Tool_Operand_Slot {
			testing.expect_value(t, tool_mutable_operand(row.intent, slot, {ticket = .Separate_File}), slot in row.expected)
		}
	}
}
