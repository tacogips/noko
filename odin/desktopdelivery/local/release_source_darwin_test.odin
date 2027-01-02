#+test

#+build darwin
package deliverylocal

import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
RELEASE_FIXTURE_VERSION :: "1.2.3-beta.2+offline"
@(private = "file")
RELEASE_FIXTURE_BUILD :: dd.ID{0 = 0x2f}
@(private = "file")
RELEASE_FIXTURE_STAGE :: dd.ID{15 = 0x53}

// Inert bytes with a Darwin arm64 header, macOS build version, the one dyld
// path and a bounded signature range. Tests never execute these bytes.
@(private = "file")
RELEASE_FIXTURE_IMAGE :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
release_test_be32 :: proc(bytes: []u8, word: u32) {
	for i in 0..<4 do bytes[i] = u8(word >> uint(24 - i*8))
}

@(private = "file")
release_test_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	release_test_be32(out, u32(len(payload)))
	copy(out[4:8], name)
	copy(out[8:], payload)
	end := 8 + len(payload)
	release_test_be32(out[end:], hash.crc32(out[4:end]))
	return end + 4
}

@(private = "file")
release_test_icon :: proc(out: []u8) -> []u8 {
	tags := [?]string{"icp4", "icp5", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"}
	sizes := [?]u32{16, 32, 128, 256, 512, 1024, 32, 64, 256, 512}
	at := 8
	for tag, i in tags {
		side := sizes[i]
		rows, allocated := make([]u8, int(side*(side+1)))
		if allocated != nil do return nil
		defer delete(rows)
		compressed: [dynamic]u8
		defer delete(compressed)
		if deflate.compress_zlib(&compressed, rows) != nil || len(out)-at < 65+len(compressed) do return nil
		start := at
		copy(out[at:], tag)
		copy(out[at+8:], "\x89PNG\r\n\x1a\n")
		at += 16
		header: [13]u8
		release_test_be32(header[:], side)
		release_test_be32(header[4:], side)
		header[8] = 8
		at += release_test_png_chunk(out[at:], "IHDR", header[:])
		at += release_test_png_chunk(out[at:], "IDAT", compressed[:])
		at += release_test_png_chunk(out[at:], "IEND", nil)
		release_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	release_test_be32(out[4:], u32(at))
	return out[:at]
}

@(private = "file")
Release_Fixture_Root :: enum { Workspace, Owner, Source, Toolchain }

@(private = "file")
Release_Fixture_Stage :: enum { Darwin, Portable_Plist, Portable_Tree, Different_Image, Wrong_Build }

@(private = "file")
Release_Fixture :: struct {
	path: string,
	roots: [Release_Fixture_Root]Workspace,
	lease, build_fd, stage_fd, macos_fd: posix.FD,
	build_leaf, stage_leaf, evidence_leaf: [64]u8,
	expected: Release_Source_Expected,
	build: dd.Build,
	argv: [dd.Role][16]string,
	compiler: [PATH_CAP]u8,
	output: [dd.Role][PATH_CAP+5]u8,
	icon: [64*1024]u8,
	image: [dd.Role][27]u32le,
	evidence: [STAGE_METADATA_SIZE]u8,
	creation: Stage_Creation,
}

@(private = "file")
release_fixture_close :: proc(t: ^testing.T, f: ^Release_Fixture) {
	for fd in ([?]posix.FD{f.macos_fd, f.stage_fd, f.build_fd, f.lease}) {
		if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	}
	for &root in f.roots do testing.expect_value(t, workspace_close(&root), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
release_fixture_root :: proc(f: ^Release_Fixture, root: Release_Fixture_Root) -> Release_Source_Root {
	dir := &f.roots[root].directory
	return {dir.id, string(dir.path[:dir.length])}
}

@(private = "file")
release_fixture_build_record :: proc(t: ^testing.T, f: ^Release_Fixture, build: ^dd.Build) -> (dd.Build_Pin, bool) {
	buffer: [4096]u8
	bytes := write_build_record(buffer[:], RELEASE_FIXTURE_BUILD, build)
	if !testing.expect(t, len(bytes) > 0) do return {}, false
	fd := posix.openat(f.build_fd, BUILD_RECORD, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, file_mode(0o600))
	if !testing.expect(t, fd >= 0) do return {}, false
	err := write_all(fd, bytes)
	closed := posix.close(fd)
	return {RELEASE_FIXTURE_BUILD, hash_bytes(bytes)}, testing.expect(t, err == .None && closed == .OK)
}

@(private = "file")
release_fixture_tree :: proc(bundle: ^dd.Bundle, portable: bool) -> dd.Digest {
	// Independent fixture encoding. The portable tree has a different header
	// and uses four bytes for the kind, role and mode together.
	buffer: [4096]u8
	format := "noko.desktop.tree.v1" if portable else "noko-desktop-tree/v1"
	release_test_be32(buffer[:], u32(len(format)))
	at := 4 + copy(buffer[4:], format)
	release_test_be32(buffer[at:], u32(len(bundle.members)))
	at += 4
	for m in bundle.members {
		release_test_be32(buffer[at:], u32(len(m.name)))
		at += 4
		at += copy(buffer[at:], m.name)
		if portable {
			buffer[at], buffer[at+1] = u8(m.kind), u8(m.role)
			buffer[at+2], buffer[at+3] = u8(m.mode >> 8), u8(m.mode)
			at += 4
		} else {
			release_test_be32(buffer[at:], u32(m.kind))
			release_test_be32(buffer[at+4:], u32(m.role))
			release_test_be32(buffer[at+8:], u32(m.mode))
			at += 12
		}
		release_test_be32(buffer[at:], u32(m.length >> 32))
		release_test_be32(buffer[at+4:], u32(m.length))
		at += 8
		digest := m.digest
		at += copy(buffer[at:], digest[:])
	}
	return hash_bytes(buffer[:at])
}

@(private = "file")
release_fixture_stage :: proc(t: ^testing.T, f: ^Release_Fixture, icon: []u8, variant: Release_Fixture_Stage) -> bool {
	workspace := &f.roots[.Workspace]
	device := workspace.directory.id.device
	bundle := dd.Bundle{version = f.build.version, build_number = f.build.build_number,
	                    build_digest = f.expected.build.digest, members = BUNDLE_LAYOUT}
	if variant == .Wrong_Build do bundle.build_digest[0] ~= 1
	dirs: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in dirs do fd = -1
	defer {
		#reverse for fd in dirs {
			if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
		}
	}
	cleanup: dd.Error
	root, made := stage_create_directory(f.stage_fd, dd.BUNDLE_NAME, device, &f.creation, 0, &cleanup)
	if !testing.expect(t, made == .None && cleanup == .None) do return false
	dirs[0] = root
	plist: [4096]u8
	plist_bytes := transmute([]u8)render_plist(bundle.version, bundle.build_number, plist[:])
	portable_plist: []u8
	defer if portable_plist != nil do delete(portable_plist)
	if variant == .Portable_Plist {
		err: dd.Error
		portable_plist, err = dd.render_plist(bundle.version, bundle.build_number, context.allocator)
		if !testing.expect_value(t, err, dd.Error.None) do return false
		plist_bytes = portable_plist
	}
	other_image := f.image[.CLI]
	other_image[26] = 30
	for part, i in install_layout {
		parent := dirs[part.parent+1]
		if part.kind == .Directory {
			fd, created := stage_create_directory(parent, part.name, device, &f.creation, i+1, &cleanup)
			if !testing.expect(t, created == .None && cleanup == .None) do return false
			dirs[i+1] = fd
			continue
		}
		bytes := icon
		if part.kind == .Plist do bytes = plist_bytes
		if part.kind == .Executable do bytes = mem.slice_to_bytes(f.image[part.role][:])
		if variant == .Different_Image && part.kind == .Executable && part.role == .CLI {
			bytes = mem.slice_to_bytes(other_image[:])
		}
		bundle.members[i].length = u64(len(bytes))
		bundle.members[i].digest = hash_bytes(bytes)
		err := stage_write_member(parent, part.name, device, bundle.members[i].mode, bytes, &f.creation, i+1, &cleanup)
		if !testing.expect(t, err == .None && cleanup == .None) do return false
	}
	for fd in dirs {
		if fd >= 0 && !testing.expect(t, posix.fchmod(fd, file_mode(0o755)) == .OK) do return false
	}
	f.macos_fd = posix.openat(dirs[3], ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, f.macos_fd >= 0) do return false
	bundle.tree_digest = release_fixture_tree(&bundle, variant == .Portable_Tree)
	receipt: [4096]u8
	manifest := write_bundle_record(receipt[:], RELEASE_FIXTURE_STAGE, &bundle)
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(f.stage_fd, BUNDLE_RECORD, 0o600, manifest, &id), dd.Error.None) do return false
	f.expected.bundle = {RELEASE_FIXTURE_STAGE, hash_bytes(manifest)}
	f.expected.tree, f.expected.icon = bundle.tree_digest, hash_bytes(icon)
	err := stage_seal_metadata(workspace, f.stage_fd, dd.BUNDLE_NAME, f.expected.bundle, f.creation, &cleanup)
	if !testing.expect(t, err == .None && cleanup == .None) do return false
	owner_fd := f.roots[.Owner].directory.fd
	evidence, opened := open_node(owner_fd, cstring(raw_data(f.evidence_leaf[:])), FILE_MODE, 0o400)
	if !testing.expect_value(t, opened, dd.Error.None) do return false
	read := read_exact(evidence.fd, f.evidence[:], 0)
	closed := close_fd(evidence.fd)
	return testing.expect(t, read == .None && closed == .None)
}

@(private = "file")
release_fixture_make :: proc(t: ^testing.T, f: ^Release_Fixture, variant := Release_Fixture_Stage.Darwin) -> bool {
	f.lease, f.build_fd, f.stage_fd, f.macos_fd = -1, -1, -1, -1
	path, made := os.make_directory_temp("", "noko release source-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	names := [Release_Fixture_Root]string{.Workspace = "spaced workspace", .Owner = "run owner",
	                                      .Source = "reviewed source", .Toolchain = "reviewed toolchain"}
	for name, i in names {
		child := fmt.tprintf("%s/%s", path, name)
		if !testing.expect_value(t, os.make_directory(child, os.perm(0o700)), nil) do return false
		file, opened := os.open(child)
		if !testing.expect_value(t, opened, nil) do return false
		fd := posix.FD(os.fd(file))
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK {
			testing.expect_value(t, os.close(file), nil)
			testing.expect(t, false, "fixture root stat")
			return false
		}
		pinned, err := workspace_open(fd, identity(st))
		f.roots[i] = pinned
		closed := os.close(file)
		if !testing.expect(t, err == .None && closed == nil) do return false
	}
	ws, owner := &f.roots[.Workspace], &f.roots[.Owner]
	if !testing.expect_value(t, workspace_bind_stage_metadata(ws, owner), dd.Error.None) do return false
	lease, acquired := work_lock(owner)
	f.lease = lease
	if !testing.expect_value(t, acquired, dd.Error.None) do return false

	e := &f.expected
	e.workspace, e.metadata_owner = release_fixture_root(f, .Workspace), release_fixture_root(f, .Owner)
	e.source, e.toolchain = release_fixture_root(f, .Source), release_fixture_root(f, .Toolchain)
	e.version, e.revision = RELEASE_FIXTURE_VERSION, "0123456789abcdef0123456789abcdef01234567"
	e.soko_revision, e.target = SOKO_BUILD_REVISION, "darwin-arm64"
	e.build_number, e.minimum_build_number = 93, 90
	e.source_digest, e.toolchain_digest = {0 = 101}, {0 = 102}
	e.dependencies = {{ "emaki", {0 = 1}}, {"hako-sqlite", {0 = 2}}, {"http-tls", {0 = 3}}, {"soko", {0 = 4}}}
	f.build = {version = e.version, build_number = e.build_number, revision = e.revision,
	           source = e.source_digest, compiler = e.toolchain_digest, mode = .Release, target = "darwin_arm64",
	           dependencies = e.dependencies[:]}
	build_name := pin_name("build-", RELEASE_FIXTURE_BUILD, &f.build_leaf)
	stage_name := pin_name("stage-", RELEASE_FIXTURE_STAGE, &f.stage_leaf)
	_ = pin_name("stage-metadata-", RELEASE_FIXTURE_STAGE, &f.evidence_leaf)
	for name, i in ([?]cstring{build_name, stage_name}) {
		if !testing.expect(t, posix.mkdirat(ws.directory.fd, name, file_mode(0o700)) == .OK) do return false
		fd := posix.openat(ws.directory.fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return false
		if i == 0 {f.build_fd = fd} else {f.stage_fd = fd}
	}
	compiler := fmt.bprintf(f.compiler[:], "%s/odin", e.toolchain.path)
	roles := [dd.Role]cstring{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
	role_sources := ROLE_SOURCE
	role_vets := ROLE_VET
	for leaf, role in roles {
		f.image[role] = RELEASE_FIXTURE_IMAGE
		f.image[role][26] = u32le(u32(role)+1)
		bytes := mem.slice_to_bytes(f.image[role][:])
		id: dd.Root_ID
		if !testing.expect_value(t, write_leaf(f.build_fd, leaf, 0o755, bytes, &id), dd.Error.None) do return false
		f.build.members[role] = {string(leaf), .Executable, role, 0o755, u64(len(bytes)), hash_bytes(bytes)}
		output := fmt.bprintf(f.output[role][:], "-out:%s/.build-2f000000000000000000000000000000/%s",
		                      e.workspace.path, string(leaf))
		f.argv[role] = {compiler, "build", role_sources[role], "-target:darwin_arm64", "-minimum-os-version:14.0",
		                "-thread-count:1", "-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
		                "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", role_vets[role],
		                "-o:speed", output, "-define:NOKO_VERSION=" + RELEASE_FIXTURE_VERSION}
		count := 16 if role == .CLI else 15
		e.arguments[role] = f.argv[role][:count]
		f.build.arguments[role] = f.argv[role][:count]
	}
	pin, written := release_fixture_build_record(t, f, &f.build)
	if !written do return false
	e.build = pin
	icon := release_test_icon(f.icon[:])
	if !testing.expect(t, len(icon) > 0) do return false
	return release_fixture_stage(t, f, icon, variant)
}

@(private = "file")
release_fixture_live :: proc(_: rawptr) -> dd.Error {return .None}

@(private = "file")
release_expect_denial :: proc(t: ^testing.T, f: ^Release_Fixture, e: Release_Source_Expected,
                              primary: dd.Error, lease := Release_Source_Lease{current = release_fixture_live}) {
	got, outcome := read_release_source(&f.roots[.Workspace], e, lease, context.allocator)
	defer release_source_destroy(&got)
	testing.expect_value(t, outcome.primary, primary)
	testing.expect_value(t, outcome.cleanup, dd.Error.None)
	testing.expect(t, got.build == {} && got.bundle == {} && got.description == {} &&
	                  got.target == "" && got.allocator.procedure == nil)
	for bytes in got.files do testing.expect(t, bytes == nil)
}

@(test)
release_source_reads_held_darwin_snapshot :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	// lifetime: fixture owners, paths and argv are retained for every source read.
	if !release_fixture_make(t, &f) do return
	got, outcome := read_release_source(&f.roots[.Workspace], f.expected, {current = release_fixture_live}, context.allocator)
	defer release_source_destroy(&got)
	if !testing.expect(t, outcome.primary == .None && outcome.cleanup == .None && outcome.decision == .Allow) do return
	testing.expect_value(t, got.build, f.expected.build)
	testing.expect_value(t, got.bundle, f.expected.bundle)
	testing.expect_value(t, got.target, "darwin-arm64")
	testing.expect_value(t, got.description.version, RELEASE_FIXTURE_VERSION)
	testing.expect_value(t, got.description.build_number, u64(93))
	testing.expect_value(t, got.description.tree_digest, f.expected.tree)
	testing.expect_value(t, string(got.revision[:]), f.expected.revision)
	for member, i in got.description.members {
		switch member.kind {
		case .Executable:
			testing.expect(t, release_valid_image(got.files[i]))
			testing.expect(t, slice.equal(got.files[i], mem.slice_to_bytes(f.image[member.role][:])))
		case .Directory: testing.expect(t, got.files[i] == nil)
		case .Plist: testing.expect(t, hash_bytes(got.files[i]) == member.digest)
		case .Icon: testing.expect(t, hash_bytes(got.files[i]) == f.expected.icon)
		case .Invalid: testing.expect(t, false, "unexpected member")
		}
	}
	testing.expect(t, !release_valid_image(got.files[1]))
	release_source_destroy(&got)
	testing.expect(t, got.allocator.procedure == nil && got.description.version == "")
	// The source read released its lock and left both generations readable.
	fd, locked := work_lock(&f.roots[.Workspace])
	testing.expect_value(t, locked, dd.Error.None)
	testing.expect_value(t, close_fd(fd), dd.Error.None)
	build_names := BUILD_NAMES
	stage_names := STAGE_NAMES
	testing.expect_value(t, exact_names(f.build_fd, build_names[:]), dd.Error.None)
	testing.expect_value(t, exact_names(f.stage_fd, stage_names[:]), dd.Error.None)

	stale := f.expected
	stale.soko_revision = "2596ef557673c1391ce557dfe8f5ee01d1c991be"
	release_expect_denial(t, &f, stale, .Authority)
}

@(test)
release_source_binds_every_dependency_and_role_vector :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	for requested, i in f.expected.dependencies {
		deps := f.expected.dependencies
		deps[i].identity[0] = requested.identity[0]+10
		b := f.build
		b.dependencies = deps[:]
		e := f.expected
		pin, ok := release_fixture_build_record(t, &f, &b)
		if !ok do return
		e.build = pin
		release_expect_denial(t, &f, e, .Pin)
	}
	role_leaves := ROLE_LEAF
	for role in dd.Role {
		for word in 0..<len(f.build.arguments[role]) {
			args := f.argv[role]
			primary := dd.Error.Record
			switch word {
			case 0:
				args[word] = "/different compiler/odin"
				primary = .Pin
			case 14:
				args[word] = fmt.tprintf("-out:/other parent/.build-2f000000000000000000000000000000/%s", role_leaves[role])
				primary = .Pin
			case:
				args[word] = "unexpected"
			}
			b := f.build
			b.arguments[role] = args[:len(b.arguments[role])]
			pin, ok := release_fixture_build_record(t, &f, &b)
			if !ok do return
			e := f.expected
			e.build = pin
			release_expect_denial(t, &f, e, primary)
		}
	}
	for mutation in 0..<5 {
		deps := f.expected.dependencies
		b := f.build
		b.dependencies = deps[:]
		check_args := f.argv
		primary := dd.Error.Record
		switch mutation {
		case 0: b.dependencies = deps[:len(deps)-1]
		case 1: deps[0], deps[1] = deps[1], deps[0]
		case 2: b.target = "darwin-arm64"
		case 3: b.arguments[.App] = b.arguments[.App][:14]
		case 4:
			b.mode = .Check
			for role in dd.Role {
				check_args[role][13] = "-o:none"
				b.arguments[role] = check_args[role][:len(f.build.arguments[role])]
			}
			primary = .Pin
		}
		pin, ok := release_fixture_build_record(t, &f, &b)
		if !ok do return
		e := f.expected
		e.build = pin
		release_expect_denial(t, &f, e, primary)
	}
}

@(test)
release_source_requires_current_roots_pins_and_creation_evidence :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	e := f.expected
	e.target = "darwin_arm64"
	release_expect_denial(t, &f, e, .Authority)
	e = f.expected
	e.build.digest = {}
	release_expect_denial(t, &f, e, .Pin)
	e = f.expected
	e.bundle.digest = {}
	release_expect_denial(t, &f, e, .Pin)
	e = f.expected
	e.tree[0] ~= 1
	release_expect_denial(t, &f, e, .Pin)
	e = f.expected
	e.icon[0] ~= 1
	release_expect_denial(t, &f, e, .Icon)
	e = f.expected
	e.build.digest[0] ~= 1
	release_expect_denial(t, &f, e, .Pin)
	e = f.expected
	e.bundle.digest[0] ~= 1
	release_expect_denial(t, &f, e, .Identity)
	e = f.expected
	e.source.id.inode ~= 1
	release_expect_denial(t, &f, e, .Identity)
	owner := &f.roots[.Owner]
	ws := &f.roots[.Workspace]
	ws.metadata_store = nil
	release_expect_denial(t, &f, f.expected, .Authority)
	if !testing.expect_value(t, workspace_bind_stage_metadata(ws, owner), dd.Error.None) do return

	name := cstring(raw_data(f.evidence_leaf[:]))
	if !testing.expect(t, posix.renameat(owner.directory.fd, name, owner.directory.fd, "held-evidence") == .OK) do return
	release_expect_denial(t, &f, f.expected, .Identity)
	for kind in 0..<4 {
		bytes := f.evidence
		// Rewrite the checksum so each semantic guard sees a well-sized record.
		at := len(STAGE_METADATA_MAGIC)
		pins := at+16+48
		switch kind {
		case 0: bytes[at+15] ~= 1 // workspace ID
		case 1: bytes[at+16] ~= 1 // bundle generation
		case 2: bytes[pins+16] = 0xff // invalid stamp
		case 3:
			zero_inode: [8]u8
			copy(bytes[pins+8:pins+16], zero_inode[:])
		}
		end := len(bytes)-len(dd.Digest{})
		sum := record_digest(bytes[:end])
		copy(bytes[end:], sum[:])
		id: dd.Root_ID
		if !testing.expect_value(t, write_leaf(owner.directory.fd, name, 0o400, bytes[:], &id), dd.Error.None) do return
		release_expect_denial(t, &f, f.expected, .Identity)
		if !testing.expect(t, posix.unlinkat(owner.directory.fd, name, {}) == .OK) do return
	}
	if !testing.expect(t, posix.renameat(owner.directory.fd, "held-evidence", owner.directory.fd, name) == .OK) do return
	if !testing.expect(t, posix.close(f.lease) == .OK) do return
	f.lease = -1
	release_expect_denial(t, &f, f.expected, .Authority)
}

@(test)
release_source_rejects_foreign_stage_formats_and_cross_record_drift :: proc(t: ^testing.T) {
	for primary, variant in ([Release_Fixture_Stage]dd.Error{
		.Darwin = .None,
		.Portable_Plist = .Metadata, .Portable_Tree = .Record,
		.Different_Image = .Identity, .Wrong_Build = .Pin,
	}) {
		if primary == .None do continue
		f: Release_Fixture
		defer release_fixture_close(t, &f)
		if !release_fixture_make(t, &f, variant) do return
		release_expect_denial(t, &f, f.expected, primary)
	}
}

@(private = "file")
Release_Fixture_Drift :: struct {
	calls: int,
	from, to: posix.FD,
	leaf: cstring,
	cancel: bool,
}

@(private = "file")
release_fixture_drift :: proc(data: rawptr) -> dd.Error {
	state := (^Release_Fixture_Drift)(data)
	state.calls += 1
	if state.calls != 2 do return .None
	if state.cancel do return .Cancelled
	return .None if posix.renameat(state.from, "replacement", state.to, state.leaf) == .OK else .IO
}

@(test)
release_source_reopens_files_and_evidence_after_observation :: proc(t: ^testing.T) {
	for replacement in 0..<4 {
		f: Release_Fixture
		defer release_fixture_close(t, &f)
		if !release_fixture_make(t, &f) do return
		owner_fd := f.roots[.Owner].directory.fd
		state := Release_Fixture_Drift{from = owner_fd}
		mode := u16(0o755)
		bytes := mem.slice_to_bytes(f.image[.CLI][:])
		primary := dd.Error.Identity
		switch replacement {
		case 0:
			state.to, state.leaf = f.macos_fd, "noko"
		case 1:
			state.to, state.leaf = owner_fd, cstring(raw_data(f.evidence_leaf[:]))
			bytes, mode = f.evidence[:], 0o400
		case 2:
			state.from = f.roots[.Workspace].directory.fd
			state.to, state.leaf = f.build_fd, "noko"
		case 3:
			state.cancel = true
			primary = .Cancelled
		}
		if !state.cancel {
			id: dd.Root_ID
			if !testing.expect_value(t, write_leaf(state.from, "replacement", mode, bytes, &id), dd.Error.None) do return
		}
		// lifetime: the synchronous callback borrows state and the fixture names.
		release_expect_denial(t, &f, f.expected, primary, {data = &state, current = release_fixture_drift})
		testing.expect(t, state.calls == 2)
	}
}

@(test)
release_source_rejects_fifo_hard_link_and_extra_member :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	workspace := &f.roots[.Workspace].directory
	if !testing.expect(t, posix.linkat(f.build_fd, "noko", workspace.fd, "hard-link", {}) == .OK) do return
	release_expect_denial(t, &f, f.expected, .Identity)
	if !testing.expect(t, posix.unlinkat(workspace.fd, "hard-link", {}) == .OK) do return
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(f.macos_fd, "extra", 0o644, transmute([]u8)string("extra"), &id), dd.Error.None) do return
	release_expect_denial(t, &f, f.expected, .Membership)
	if !testing.expect(t, posix.unlinkat(f.macos_fd, "extra", {}) == .OK) do return
	if !testing.expect(t, posix.unlinkat(f.build_fd, "noko", {}) == .OK) do return
	if !testing.expect(t, posix.symlinkat("noko-app", f.build_fd, "noko") == .OK) do return
	release_expect_denial(t, &f, f.expected, .Identity)
	if !testing.expect(t, posix.unlinkat(f.build_fd, "noko", {}) == .OK) do return
	path := fmt.tprintf("%s/%s/noko", f.expected.workspace.path, cstring(raw_data(f.build_leaf[:])))
	fifo: [PATH_CAP]u8
	copy(fifo[:], path)
	if !testing.expect(t, posix.mkfifo(cstring(raw_data(fifo[:])), {.IRUSR, .IWUSR}) == .OK) do return
	release_expect_denial(t, &f, f.expected, .Identity)
}

@(test)
release_source_validates_actual_build_image_after_repin :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	mach := f.image[.Storage]
	mach[2] = 1 // Wrong Mach-O subtype, valid lengths and record checksum.
	bytes := mem.slice_to_bytes(mach[:])
	id: dd.Root_ID
	if !testing.expect(t, posix.unlinkat(f.build_fd, "noko-storage", {}) == .OK) ||
	   !testing.expect_value(t, write_leaf(f.build_fd, "noko-storage", 0o755, bytes, &id), dd.Error.None) {
		return
	}
	b := f.build
	b.members[.Storage].digest = hash_bytes(bytes)
	pin, ok := release_fixture_build_record(t, &f, &b)
	if !ok do return
	e := f.expected
	e.build = pin
	release_expect_denial(t, &f, e, .Image)
}

@(private = "file")
Release_Failing_Allocator :: struct {
	backing: mem.Allocator,
	calls, at: int,
}

@(private = "file")
release_fail_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Release_Failing_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.at do return nil, .Out_Of_Memory
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
release_source_allocation_failures_return_no_snapshot :: proc(t: ^testing.T) {
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	state := Release_Failing_Allocator{backing = context.allocator}
	// lifetime: each snapshot is destroyed while its backing allocator state is live.
	allocator := mem.Allocator{procedure = release_fail_allocation, data = &state}
	ws := &f.roots[.Workspace]
	lease := Release_Source_Lease{current = release_fixture_live}
	baseline, accepted := read_release_source(ws, f.expected, lease, allocator)
	release_source_destroy(&baseline)
	if !testing.expect(t, accepted.primary == .None && accepted.cleanup == .None && state.calls > 0) do return
	count := state.calls
	for at in 1..=count {
		state.calls, state.at = 0, at
		got, outcome := read_release_source(ws, f.expected, lease, allocator)
		testing.expectf(t, outcome.primary == .Allocation && outcome.cleanup == .None &&
		                got.allocator.procedure == nil, "allocation %d of %d: %v", at, count, outcome)
		release_source_destroy(&got)
	}
}

@(test)
release_source_continuity_detects_equal_byte_replacements :: proc(t: ^testing.T) {
	for replacement in 0..<3 {
		f: Release_Fixture
		defer release_fixture_close(t, &f)
		if !release_fixture_make(t, &f) do return
		ws, store := &f.roots[.Workspace], &f.roots[.Owner]
		lease := Release_Source_Lease{current = release_fixture_live}
		first, admitted := read_release_source(ws, f.expected, lease, context.allocator)
		defer release_source_destroy(&first)
		if !testing.expect(t, admitted == refusal(.None)) do return
		second, repeated := read_release_source(ws, f.expected, lease, context.allocator)
		defer release_source_destroy(&second)
		if !testing.expect(t, repeated == refusal(.None) && release_source_same_continuity(&first, &second)) do return
		empty: Release_Source
		testing.expect(t, !release_source_same_continuity(&first, nil))
		testing.expect(t, !release_source_same_continuity(&empty, &empty))

		evidence := cstring(raw_data(f.evidence_leaf[:]))
		id: dd.Root_ID
		switch replacement {
		case 0: // Exact same evidence bytes on a distinct node.
			if !testing.expect_value(t, write_leaf(store.directory.fd, "new-evidence", 0o400, f.evidence[:], &id), dd.Error.None) do return
			if !testing.expect(t, posix.renameat(store.directory.fd, "new-evidence", store.directory.fd, evidence) == .OK) do return
		case 1: // Exact same build bytes on a distinct executable node.
			bytes := mem.slice_to_bytes(f.image[.CLI][:])
			if !testing.expect_value(t, write_leaf(ws.directory.fd, "new-image", 0o755, bytes, &id), dd.Error.None) do return
			if !testing.expect(t, posix.renameat(ws.directory.fd, "new-image", f.build_fd, "noko") == .OK) do return
		case 2: // A different staged app with independently valid new creation evidence.
			stage := cstring(raw_data(f.stage_leaf[:]))
			if !testing.expect(t, posix.renameat(ws.directory.fd, stage, ws.directory.fd, "prior-stage") == .OK &&
			                      posix.renameat(store.directory.fd, evidence, store.directory.fd, "prior-evidence") == .OK) {
				return
			}
			stage_closed := posix.close(f.stage_fd)
			macos_closed := posix.close(f.macos_fd)
			f.stage_fd, f.macos_fd = -1, -1
			if !testing.expect(t, stage_closed == .OK && macos_closed == .OK &&
			                      posix.mkdirat(ws.directory.fd, stage, file_mode(0o700)) == .OK) {
				return
			}
			f.stage_fd = posix.openat(ws.directory.fd, stage, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, f.stage_fd >= 0) do return
			f.creation = {}
			icon_size := int(first.description.members[7].length)
			if !release_fixture_stage(t, &f, f.icon[:icon_size], .Darwin) do return
		}
		replaced, read := read_release_source(ws, f.expected, lease, context.allocator)
		defer release_source_destroy(&replaced)
		if !testing.expect(t, read == refusal(.None) && first.description == replaced.description &&
		                      first.build == replaced.build && first.bundle == replaced.bundle) {
			return
		}
		for bytes, i in first.files do testing.expect(t, slice.equal(bytes, replaced.files[i]))
		testing.expect(t, !release_source_same_continuity(&first, &replaced))
		testing.expect(t, release_source_same_continuity(&first, &second))
	}
}

@(test)
read_release_observe_native_evidence_decode_order :: proc(t: ^testing.T) {
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	for cut in 0..=2 {
		trace := Release_Observe_Trace{stop_at = cut}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		creation, failure := release_decode_evidence_checked(f.evidence[:], f.expected.workspace.id, f.expected.bundle, &io)
		if cut == 0 {
			testing.expect(t, creation == f.creation && failure == {} && trace.ticks == 2)
		} else {
			testing.expect(t, creation == {} && failure == {primary = .Timeout} && trace.ticks == cut)
		}
	}
	for fault in 0..<5 {
		trace := Release_Observe_Trace{stop_at = 2}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		bytes, id, pin := f.evidence, f.expected.workspace.id, f.expected.bundle
		count := len(bytes)
		switch fault {
		case 0: count -= 1
		case 1: bytes[0] ~= 1
		case 2: bytes[len(bytes)-1] ~= 1
		case 3: id.inode ~= 1
		case 4: pin.generation[0] ~= 1
		}
		creation, failure := release_decode_evidence_checked(bytes[:count], id, pin, &io)
		testing.expect(t, creation == {} && failure == {primary = .Identity})
		testing.expect_value(t, trace.ticks, 0 if fault == 0 else 1)
	}
}

@(test)
read_release_observe_native_build_and_evidence_cuts :: proc(t: ^testing.T) {
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	e := &f.expected
	parent := &f.roots[.Workspace].directory
	store := &f.roots[.Owner].directory
	build_name := cstring(raw_data(f.build_leaf[:]))
	evidence_name := cstring(raw_data(f.evidence_leaf[:]))
	build_cuts, all_cuts := 0, 0
	for cut := 0; cut <= all_cuts; cut += 1 {
		trace := Release_Observe_Trace{stop_at = cut}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		r: Release_Source_Read
		bytes, build_fault := release_hold_build_record_checked(&r, parent.fd, build_name, parent.id.device, context.allocator, &io)
		defer if bytes != nil do delete(bytes)
		raw := [STAGE_METADATA_SIZE]u8{0 = 0xee}
		unpublished := raw
		creation, evidence_fault := release_hold_evidence_checked(&r, store, evidence_name, e.workspace.id, e.bundle, &raw, &io)
		closed := release_close_read_checked(&r, &io)
		if cut == 0 {
			if !testing.expect(t, build_fault == {} && evidence_fault == {} && closed == {}) do return
			testing.expect(t, hash_bytes(bytes) == e.build.digest && creation == f.creation && raw == f.evidence)
			all_cuts = trace.ticks
			testing.expect(t, all_cuts > 20)
		} else {
			testing.expect(t, creation == {} && raw == unpublished && trace.ticks == cut)
			testing.expect(t, evidence_fault == {primary = .Timeout} && closed == evidence_fault)
			if build_fault == {} {
				testing.expect(t, bytes != nil)
			} else {
				testing.expect(t, bytes == nil && build_fault == {primary = .Timeout})
				build_cuts = cut
			}
		}
		testing.expect(t, !r.build_box.held && !r.build_record.held && !r.evidence.held && trace.ticks == (all_cuts if cut == 0 else cut))
	}
	testing.expect(t, build_cuts > 0 && build_cuts < all_cuts)

	short: [1]u8
	short_id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(store.fd, "short-evidence", 0o400, short[:], &short_id), dd.Error.None) do return
	for name in ([?]cstring{"missing-evidence", "short-evidence", evidence_name}) {
		refusal_trace := Release_Observe_Trace{stop_at = all_cuts - build_cuts}
		refusal_progress := read_progress_begin({&refusal_trace, release_observe_test_tick})
		refusal_io := Read_IO_Check{progress = &refusal_progress}
		held: Release_Source_Read
		raw := [STAGE_METADATA_SIZE]u8{0 = 0xee}
		unpublished := raw
		pin := e.bundle
		pin.digest[0] ~= 1
		creation, failure := release_hold_evidence_checked(&held, store, name, e.workspace.id, pin, &raw, &refusal_io)
		testing.expect(t, creation == {} && raw == unpublished && failure == {primary = .Identity})
		ticks := refusal_trace.ticks
		testing.expect(t, ticks < refusal_trace.stop_at && release_close_read_checked(&held, &refusal_io) == failure)
		testing.expect(t, refusal_trace.ticks == ticks && !held.evidence.held)
	}

	// Remove one exact member. At clean EOF the build reader refuses
	// membership and cannot enter the evidence reader.
	if !testing.expect_value(t, posix.unlinkat(f.build_fd, "noko-storage", {}), posix.result.OK) do return
	trace := Release_Observe_Trace{}
	progress := read_progress_begin({&trace, release_observe_test_tick})
	io := Read_IO_Check{progress = &progress}
	r: Release_Source_Read
	bytes, failure := release_hold_build_record_checked(&r, parent.fd, build_name, parent.id.device, context.allocator, &io)
	defer if bytes != nil do delete(bytes)
	ticks := trace.ticks
	testing.expect(t, bytes == nil && failure == {primary = .Membership} && !r.build_record.held)
	raw: [STAGE_METADATA_SIZE]u8
	creation, evidence_failure := release_hold_evidence_checked(&r, store, evidence_name, e.workspace.id, e.bundle, &raw, &io)
	testing.expect(t, creation == {} && evidence_failure == failure && trace.ticks == ticks && !r.evidence.held)
	testing.expect(t, release_close_read_checked(&r, &io) == failure && !r.build_box.held && trace.ticks == ticks)
}

@(private = "file")
release_observe_test_prepare :: proc(t: ^testing.T, f: ^Release_Fixture, r: ^Release_Source_Read,
                                      out: ^Release_Source, allocator: mem.Allocator) -> bool {
	d := &f.roots[.Workspace].directory
	name := cstring(raw_data(f.stage_leaf[:]))
	if !testing.expect_value(t, release_open_node(&r.stage_box, d.fd, name, DIR_MODE | 0o700, d.id.device, &r.cleanup), dd.Error.None) {
		return false
	}
	out.allocator = allocator
	for part, i in install_layout {
		if part.kind == .Executable do out.files[i] = mem.slice_to_bytes(f.image[part.role][:])
	}
	return true
}

@(private = "file")
release_observe_test_free :: proc(t: ^testing.T, out: ^Release_Source) {
	for part, i in install_layout {
		if (part.kind == .Plist || part.kind == .Icon) && out.files[i] != nil {
			testing.expect_value(t, delete(out.files[i], out.allocator), nil)
			out.files[i] = nil
		}
	}
}

@(test)
read_release_observe_native_app_and_currency_cuts :: proc(t: ^testing.T) {
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	e := &f.expected
	d := &f.roots[.Workspace].directory
	store := &f.roots[.Owner].directory
	manifest, read := read_leaf(f.stage_fd, BUNDLE_RECORD, 0o600, dd.MAX_RECORD_BYTES, context.allocator)
	defer if manifest != nil do delete(manifest)
	if !testing.expect_value(t, read, dd.Error.None) do return
	bundle, parsed := parse_bundle_record(manifest, e.bundle)
	if !testing.expect_value(t, parsed, dd.Error.None) do return

	all_cuts := 0
	for cut := 0; cut <= all_cuts; cut += 1 {
		trace := Release_Observe_Trace{stop_at = cut}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		r: Release_Source_Read
		defer {
			before := trace.ticks
			testing.expect_value(t, release_close_read_checked(&r, &io).cleanup, dd.Error.None)
			testing.expect_value(t, trace.ticks, before)
		}
		out: Release_Source
		defer release_observe_test_free(t, &out)
		if !release_observe_test_prepare(t, &f, &r, &out, context.allocator) do return
		failure := release_observe_app_checked(&r, &f.creation, &bundle, e, &out, &io)
		if cut != 0 {
			testing.expect(t, failure == {primary = .Timeout} && trace.ticks == cut && out.description == {})
			for part, i in install_layout {
				if part.kind == .Executable {
					testing.expect(t, raw_data(out.files[i]) == raw_data(mem.slice_to_bytes(f.image[part.role][:])))
				} else {
					testing.expect(t, out.files[i] == nil)
				}
			}
			continue
		}
		if !testing.expect(t, failure == {} && out.description.members == bundle.members &&
		                      out.description.tree_digest == e.tree) {
			return
		}
		all_cuts = trace.ticks
		testing.expect(t, all_cuts > 50)
		for member, i in bundle.members {
			if member.kind != .Directory do testing.expect(t, hash_bytes(out.files[i]) == member.digest)
		}

		build_name := cstring(raw_data(f.build_leaf[:]))
		evidence_name := cstring(raw_data(f.evidence_leaf[:]))
		build, build_failure := release_hold_build_record_checked(&r, d.fd, build_name, d.id.device, context.allocator, &io)
		defer if build != nil do delete(build)
		if !testing.expect(t, build_failure == {}) do return
		for part in install_layout {
			if part.kind != .Executable do continue
			failed := release_open_node_checked(&r.images[part.role], r.build_box.fd, part.name, part.mode, d.id.device, &io)
			if !testing.expect(t, failed == {}) do return
		}
		raw: [STAGE_METADATA_SIZE]u8
		_, evidence_failure := release_hold_evidence_checked(&r, store, evidence_name, d.id, e.bundle, &raw, &io)
		if !testing.expect(t, evidence_failure == {}) do return
		if !testing.expect(t, release_open_node_checked(&r.bundle_record, r.stage_box.fd, BUNDLE_RECORD, FILE_MODE | 0o600, d.id.device, &io) == {}) do return
		before := trace.ticks
		if !testing.expect(t, release_nodes_current_checked(&r, &io) == {}) do return
		currency_cuts := trace.ticks - before
		testing.expect(t, currency_cuts > 20)
		for currency_cut in 1..=currency_cuts {
			currency_trace := Release_Observe_Trace{stop_at = currency_cut}
			currency_progress := read_progress_begin({&currency_trace, release_observe_test_tick})
			currency_io := Read_IO_Check{progress = &currency_progress}
			testing.expect(t, release_nodes_current_checked(&r, &currency_io) == {primary = .Timeout})
			testing.expect_value(t, currency_trace.ticks, currency_cut)
		}
		r.images[.Storage].node.stat.st_size += 1
		trace.stop_at = trace.ticks + currency_cuts
		testing.expect(t, release_nodes_current_checked(&r, &io) == {primary = .Identity})
		testing.expect_value(t, trace.ticks, trace.stop_at - 1)
	}
}

@(test)
read_release_observe_native_app_refusal_cleanup :: proc(t: ^testing.T) {
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return
	f: Release_Fixture
	defer release_fixture_close(t, &f)
	if !release_fixture_make(t, &f) do return
	manifest, read := read_leaf(f.stage_fd, BUNDLE_RECORD, 0o600, dd.MAX_RECORD_BYTES, context.allocator)
	defer if manifest != nil do delete(manifest)
	if !testing.expect_value(t, read, dd.Error.None) do return
	bundle, parsed := parse_bundle_record(manifest, f.expected.bundle)
	if !testing.expect_value(t, parsed, dd.Error.None) do return

	Case :: enum { Clean, Stop, Creation, Bytes, Plist, Icon, Members, Tree, First_Allocation, Second_Allocation }
	faults := [Case]dd.Error{.Clean = .None, .Stop = .Timeout, .Creation = .Identity, .Bytes = .Identity,
	                         .Plist = .Metadata, .Icon = .Icon, .Members = .Pin, .Tree = .Pin,
	                         .First_Allocation = .Allocation, .Second_Allocation = .Allocation}
	clean_ticks := 0
	for expected, fault in faults {
		alloc := Release_Observe_Allocation{base = context.allocator}
		trace := Release_Observe_Trace{}
		e, creation, input := f.expected, f.creation, bundle
		other_image := f.image[.CLI]
		switch fault {
		case .Clean:
		case .Stop: trace.stop_at = clean_ticks
		case .Creation: creation.nodes[len(creation.nodes)-1].id.inode ~= 1
		case .Bytes: other_image[len(other_image)-1] ~= 1
		case .Plist: input.build_number += 1
		case .Icon: e.icon[0] ~= 1
		case .Members: input.members[1].digest[0] ~= 1
		case .Tree:
			e.tree[0] ~= 1
			trace.stop_at = clean_ticks
		case .First_Allocation: alloc.fail_at = 1
		case .Second_Allocation: alloc.fail_at = 2
		}
		alloc.fail_free = fault == .Stop || fault == .Icon || fault == .Second_Allocation
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		r: Release_Source_Read
		defer release_close_read_checked(&r, &io)
		out: Release_Source
		defer release_observe_test_free(t, &out)
		if !release_observe_test_prepare(t, &f, &r, &out, {release_observe_test_allocate, &alloc}) do return
		if fault == .Bytes do out.files[3] = mem.slice_to_bytes(other_image[:])
		failure := release_observe_app_checked(&r, &creation, &input, &e, &out, &io)
		if fault == .Clean {
			if !testing.expect(t, failure == {} && alloc.calls == 2) do return
			clean_ticks = trace.ticks
			continue
		}
		ticks := trace.ticks
		testing.expect(t, failure.primary == expected && out.description == {} && out.files[1] == nil && out.files[7] == nil)
		cleanup := dd.Error.Recovery_Required if alloc.fail_free else .None
		testing.expect(t, failure.cleanup == cleanup && alloc.frees == alloc.calls - (1 if alloc.fail_at > 0 else 0))
		if fault == .Tree do testing.expect_value(t, ticks, clean_ticks - 1)
		if fault == .Stop {
			testing.expect_value(t, ticks, clean_ticks)
			// A real EBADF during unwind must retain the earlier allocator
			// cleanup cause and the primary veto, while closing other fds.
			if !testing.expect(t, r.app[8].held && r.stage_box.held) do return
			if !testing.expect_value(t, posix.close(r.app[8].fd), posix.result.OK) do return
		}
		testing.expect(t, release_nodes_current_checked(&r, &io) == failure)
		testing.expect(t, release_close_read_checked(&r, &io) == failure && trace.ticks == ticks)
		testing.expect(t, !r.stage_box.held && r.app == {})
	}

	trace := Release_Observe_Trace{}
	progress := read_progress_begin({&trace, release_observe_test_tick})
	io := Read_IO_Check{progress = &progress, cleanup = .IO}
	r: Release_Source_Read
	defer release_close_read_checked(&r, &io)
	out: Release_Source
	if !release_observe_test_prepare(t, &f, &r, &out, context.allocator) do return
	testing.expect(t, release_observe_app_checked(&r, &f.creation, &bundle, &f.expected, &out, &io) == {cleanup = .IO})
	held := r.stage_box.fd
	testing.expect(t, release_close_read_checked(&r, &io) == {cleanup = .IO} && trace.ticks == 0 && r.app == {})
	st: posix.stat_t
	testing.expect(t, posix.fstat(held, &st) != .OK && posix.errno() == .EBADF)
}
