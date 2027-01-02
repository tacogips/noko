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
BASELINE_FIXTURE_VERSION :: "1.2.3-beta.2+offline"
@(private = "file")
BASELINE_FIXTURE_BUILD :: dd.ID{0 = 0x2f}
@(private = "file")
BASELINE_FIXTURE_STAGE :: dd.ID{15 = 0x53}

// Inert bytes with a Darwin arm64 header, macOS build version, the one dyld
// path and a bounded signature range. Tests never execute these bytes.
@(private = "file")
BASELINE_FIXTURE_IMAGE :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
baseline_test_be32 :: proc(bytes: []u8, word: u32) {
	for i in 0..<4 do bytes[i] = u8(word >> uint(24 - i*8))
}

@(private = "file")
baseline_test_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	baseline_test_be32(out, u32(len(payload)))
	copy(out[4:8], name)
	copy(out[8:], payload)
	end := 8 + len(payload)
	baseline_test_be32(out[end:], hash.crc32(out[4:end]))
	return end + 4
}

@(private = "file")
baseline_test_icon :: proc(out: []u8) -> []u8 {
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
		baseline_test_be32(header[:], side)
		baseline_test_be32(header[4:], side)
		header[8] = 8
		at += baseline_test_png_chunk(out[at:], "IHDR", header[:])
		at += baseline_test_png_chunk(out[at:], "IDAT", compressed[:])
		at += baseline_test_png_chunk(out[at:], "IEND", nil)
		baseline_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	baseline_test_be32(out[4:], u32(at))
	return out[:at]
}

@(private = "file")
Baseline_Fixture_Root :: enum { Workspace, Owner, Source, Toolchain }

@(private = "file")
Baseline_Fixture :: struct {
	path: string,
	roots: [Baseline_Fixture_Root]Workspace,
	lease, build_fd, stage_fd: posix.FD,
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
baseline_fixture_close :: proc(t: ^testing.T, f: ^Baseline_Fixture) {
	for fd in ([?]posix.FD{f.stage_fd, f.build_fd, f.lease}) {
		if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	}
	for &root in f.roots do testing.expect_value(t, workspace_close(&root), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
baseline_fixture_root :: proc(f: ^Baseline_Fixture, root: Baseline_Fixture_Root) -> Release_Source_Root {
	dir := &f.roots[root].directory
	return {dir.id, string(dir.path[:dir.length])}
}

@(private = "file")
baseline_fixture_build_record :: proc(t: ^testing.T, f: ^Baseline_Fixture, build: ^dd.Build) -> (dd.Build_Pin, bool) {
	buffer: [4096]u8
	bytes := write_build_record(buffer[:], BASELINE_FIXTURE_BUILD, build)
	if !testing.expect(t, len(bytes) > 0) do return {}, false
	fd := posix.openat(f.build_fd, BUILD_RECORD, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, file_mode(0o600))
	if !testing.expect(t, fd >= 0) do return {}, false
	err := write_all(fd, bytes)
	closed := posix.close(fd)
	return {BASELINE_FIXTURE_BUILD, hash_bytes(bytes)}, testing.expect(t, err == .None && closed == .OK)
}

@(private = "file")
baseline_fixture_stage :: proc(t: ^testing.T, f: ^Baseline_Fixture, icon: []u8) -> bool {
	workspace := &f.roots[.Workspace]
	device := workspace.directory.id.device
	bundle := dd.Bundle{version = f.build.version, build_number = f.build.build_number,
	                    build_digest = f.expected.build.digest, members = BUNDLE_LAYOUT}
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
		bundle.members[i].length = u64(len(bytes))
		bundle.members[i].digest = hash_bytes(bytes)
		err := stage_write_member(parent, part.name, device, bundle.members[i].mode, bytes, &f.creation, i+1, &cleanup)
		if !testing.expect(t, err == .None && cleanup == .None) do return false
	}
	for fd in dirs {
		if fd >= 0 && !testing.expect(t, posix.fchmod(fd, file_mode(0o755)) == .OK) do return false
	}
	bundle.tree_digest = tree_digest(&bundle)
	receipt: [4096]u8
	manifest := write_bundle_record(receipt[:], BASELINE_FIXTURE_STAGE, &bundle)
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(f.stage_fd, BUNDLE_RECORD, 0o600, manifest, &id), dd.Error.None) do return false
	f.expected.bundle = {BASELINE_FIXTURE_STAGE, hash_bytes(manifest)}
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
baseline_fixture_make :: proc(t: ^testing.T, f: ^Baseline_Fixture) -> bool {
	f.lease, f.build_fd, f.stage_fd = -1, -1, -1
	path, made := os.make_directory_temp("", "noko release baseline-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	names := [Baseline_Fixture_Root]string{.Workspace = "spaced workspace", .Owner = "run owner",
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
	e.workspace, e.metadata_owner = baseline_fixture_root(f, .Workspace), baseline_fixture_root(f, .Owner)
	e.source, e.toolchain = baseline_fixture_root(f, .Source), baseline_fixture_root(f, .Toolchain)
	e.version, e.revision = BASELINE_FIXTURE_VERSION, "0123456789abcdef0123456789abcdef01234567"
	e.soko_revision, e.target = SOKO_BUILD_REVISION, "darwin-arm64"
	e.build_number, e.minimum_build_number = 93, 90
	e.source_digest, e.toolchain_digest = {0 = 101}, {0 = 102}
	e.dependencies = {{ "emaki", {0 = 1}}, {"hako-sqlite", {0 = 2}}, {"http-tls", {0 = 3}}, {"soko", {0 = 4}}}
	f.build = {version = e.version, build_number = e.build_number, revision = e.revision,
	           source = e.source_digest, compiler = e.toolchain_digest, mode = .Release, target = "darwin_arm64",
	           dependencies = e.dependencies[:]}
	build_name := pin_name("build-", BASELINE_FIXTURE_BUILD, &f.build_leaf)
	stage_name := pin_name("stage-", BASELINE_FIXTURE_STAGE, &f.stage_leaf)
	_ = pin_name("stage-metadata-", BASELINE_FIXTURE_STAGE, &f.evidence_leaf)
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
		f.image[role] = BASELINE_FIXTURE_IMAGE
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
		                "-o:speed", output, "-define:NOKO_VERSION=" + BASELINE_FIXTURE_VERSION}
		count := 16 if role == .CLI else 15
		e.arguments[role] = f.argv[role][:count]
		f.build.arguments[role] = f.argv[role][:count]
	}
	pin, written := baseline_fixture_build_record(t, f, &f.build)
	if !written do return false
	e.build = pin
	icon := baseline_test_icon(f.icon[:])
	if !testing.expect(t, len(icon) > 0) do return false
	return baseline_fixture_stage(t, f, icon)
}

@(private = "file")
baseline_fixture_roots :: proc(f: ^Baseline_Fixture) -> Release_Baseline_Roots {
	return {f.expected.workspace, f.expected.metadata_owner, f.expected.source, f.expected.toolchain}
}

@(private = "file")
baseline_fixture_inspect :: proc(t: ^testing.T, f: ^Baseline_Fixture) -> (Build_Baseline, Release_Baseline, bool) {
	ws := &f.roots[.Workspace]
	build, first := inspect_build_baseline(ws, f.expected.build, context.allocator)
	if !testing.expect_value(t, first, refusal(.None)) do return {}, {}, false
	baseline, full := inspect_release_baseline(ws, baseline_fixture_roots(f), &build, f.expected.bundle, context.allocator)
	return build, baseline, testing.expect_value(t, full, refusal(.None))
}

@(test)
release_baseline_independent_inventory_round_trips_and_matches_source :: proc(t: ^testing.T) {
	f: Baseline_Fixture
	defer baseline_fixture_close(t, &f)
	if !baseline_fixture_make(t, &f) do return
	_, baseline, ok := baseline_fixture_inspect(t, &f)
	if !ok do return

	bytes: [RELEASE_BASELINE_SIZE+1]u8
	bytes[len(bytes)-1] = 0xaa
	count, encoded := baseline_encode(bytes[:], &baseline)
	if !testing.expect(t, count == 7482 && encoded == .None && bytes[7482] == 0xaa) do return
	roots := baseline_fixture_roots(&f)
	baseline_bytes := bytes[:count]
	decoded, err := baseline_decode(baseline_bytes, roots, f.expected.build, f.expected.bundle)
	if !testing.expect(t, err == .None && baseline_equal(&baseline, &decoded)) do return
	again: [RELEASE_BASELINE_SIZE]u8
	again_count, again_err := baseline_encode(again[:], &decoded)
	testing.expect(t, again_count == count && again_err == .None && slice.equal(baseline_bytes, again[:]))

	// Independently anchored offsets, original evidence, and Darwin stat wire order.
	testing.expect(t, slice.equal(baseline_bytes[16:][:len(roots[0].path)], transmute([]u8)roots[0].path))
	pin_start :: 4 * (16 + 1024)
	build_pin := f.expected.build
	testing.expect(t, slice.equal(baseline_bytes[pin_start:][:16], build_pin.generation[:]))
	evidence_start :: pin_start + 96
	testing.expect(t, slice.equal(baseline_bytes[evidence_start:][:558], f.evidence[:]))
	node_start :: evidence_start + 558 + 9*49
	st: posix.stat_t
	if !testing.expect(t, posix.fstat(f.build_fd, &st) == .OK) do return
	mode := mode_of(st)
	testing.expect(t, bytes[node_start+16] == u8(mode >> 8) && bytes[node_start+17] == u8(mode))
	testing.expect_value(t, bytes[node_start+98], observe_metadata(f.build_fd).tag)

	lease := Release_Source_Lease{current = proc(_: rawptr) -> dd.Error {return .None}}
	source, observed := read_release_source(&f.roots[.Workspace], f.expected, lease, context.allocator)
	defer release_source_destroy(&source)
	testing.expect(t, observed == refusal(.None) && baseline_matches(&decoded, &source))
	source.build.digest[0] ~= 1
	testing.expect(t, !baseline_matches(&baseline, &source))
	empty: Release_Baseline
	testing.expect(t, !baseline_equal(&empty, &empty) && !baseline_equal(nil, &baseline) &&
	                  !baseline_matches(&baseline, nil) && !baseline_matches(nil, &source))
}

@(test)
release_baseline_codec_rejects_omissions_and_inconsistent_fields :: proc(t: ^testing.T) {
	f: Baseline_Fixture
	defer baseline_fixture_close(t, &f)
	if !baseline_fixture_make(t, &f) do return
	_, baseline, ok := baseline_fixture_inspect(t, &f)
	if !ok do return
	bytes: [RELEASE_BASELINE_SIZE+1]u8
	count, encoded := baseline_encode(bytes[:], &baseline)
	if !testing.expect(t, encoded == .None && count == RELEASE_BASELINE_SIZE) do return
	roots := baseline_fixture_roots(&f)
	build, bundle := f.expected.build, f.expected.bundle
	for length in ([?]int{0, 16, 1040, 4160, 4208, 4256, 4814, 5255, count-1, count+1}) {
		out, err := baseline_decode(bytes[:length], roots, build, bundle)
		testing.expect(t, err == .Bounds && out == {})
	}
	small, short := baseline_encode(bytes[:count-1], &baseline)
	testing.expect(t, small == 0 && short == .Bounds)
	n, missing := baseline_encode(bytes[:], nil)
	testing.expect(t, n == 0 && missing == .Record)

	for root, i in roots {
		wrong := roots
		wrong[i].id.inode ~= 1
		out, err := baseline_decode(bytes[:count], wrong, build, bundle)
		testing.expect(t, err != .None && out == {})
		wrong[i] = {root.id, fmt.tprintf("%s-other", root.path)}
		out, err = baseline_decode(bytes[:count], wrong, build, bundle)
		testing.expect(t, err == .Identity && out == {})
		bad := bytes
		bad[i*1040+16+len(root.path)+1] = 1 // nonzero byte after the path terminator
		out, err = baseline_decode(bad[:count], roots, build, bundle)
		testing.expect(t, err == .Identity && out == {})
	}
	for offset in ([?]int{4160, 4176, 4208, 4224, 4256, 4256+21, 4256+21+16, 4813}) {
		bad := bytes
		bad[offset] ~= 1
		out, err := baseline_decode(bad[:count], roots, build, bundle)
		testing.expect(t, err != .None && out == {})
	}
	for i in 0..<9 {
		for offset in ([?]int{0, 8, 16, 17}) {
			bad := bytes
			bad[4814+49*i+offset] ~= 1
			out, err := baseline_decode(bad[:count], roots, build, bundle)
			testing.expect(t, err == .Record && out == {})
		}
	}
	for i in 0..<17 {
		start := 5255 + 131*i
		for offset in ([?]int{0, 16, 26, 34, 42+8, 58+8, 74+8, 90, 98}) {
			bad := bytes
			bad[start+offset] = 0xff
			out, err := baseline_decode(bad[:count], roots, build, bundle)
			testing.expectf(t, err == .Record && out == {}, "node %d field %d", i, offset)
		}
		bad := bytes
		for &b in bad[start+8:][:8] do b = 0
		out, err := baseline_decode(bad[:count], roots, build, bundle)
		testing.expect(t, err == .Record && out == {})
		bad = bytes
		bad[start+98] = 2
		for &b in bad[start+99:][:32] do b = 0
		out, err = baseline_decode(bad[:count], roots, build, bundle)
		testing.expect(t, err == .Record && out == {})
	}

	// Negative seconds and zero generation are valid and round-trip exactly.
	bytes[5255+42] = 0xff
	for &b in bytes[5255+94:][:4] do b = 0
	decoded, err := baseline_decode(bytes[:count], roots, build, bundle)
	if !testing.expect_value(t, err, dd.Error.None) do return
	reencoded: [RELEASE_BASELINE_SIZE]u8
	size, encode_error := baseline_encode(reencoded[:], &decoded)
	testing.expect(t, size == count && encode_error == .None && slice.equal(bytes[:count], reencoded[:]))
	testing.expect(t, !baseline_equal(&baseline, &decoded))
}

@(test)
release_baseline_inspection_rejects_stale_roots_build_and_missing_stage_evidence :: proc(t: ^testing.T) {
	f: Baseline_Fixture
	defer baseline_fixture_close(t, &f)
	if !baseline_fixture_make(t, &f) do return
	build, original, ok := baseline_fixture_inspect(t, &f)
	if !ok do return
	ws, owner := &f.roots[.Workspace], &f.roots[.Owner]
	roots := baseline_fixture_roots(&f)
	for root, i in roots {
		wrong := roots
		wrong[i].id.inode ~= 1
		missing, err := inspect_release_baseline(ws, wrong, &build, f.expected.bundle, context.allocator)
		testing.expect(t, err.primary == .Identity && err.cleanup == .None && missing == {})
		wrong[i] = {root.id, fmt.tprintf("%s-other", root.path)}
		missing, err = inspect_release_baseline(ws, wrong, &build, f.expected.bundle, context.allocator)
		testing.expect(t, err.primary == .Identity && err.cleanup == .None && missing == {})
	}
	lock, locked := work_lock(ws)
	if !testing.expect_value(t, locked, dd.Error.None) do return
	blocked, busy := inspect_build_baseline(ws, f.expected.build, context.allocator)
	full, full_busy := inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
	closed := posix.close(lock)
	testing.expect(t, closed == .OK && blocked == {} && busy.primary == .Busy && full == {} && full_busy.primary == .Busy)
	ws.metadata_store = nil
	missing, unbound := inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
	ws.metadata_store = &owner.directory
	testing.expect(t, missing == {} && unbound.primary == .Authority)
	no_build: dd.Outcome
	missing, no_build = inspect_release_baseline(ws, roots, nil, f.expected.bundle, context.allocator)
	testing.expect(t, missing == {} && no_build.primary == .Pin)

	evidence := cstring(raw_data(f.evidence_leaf[:]))
	fd := owner.directory.fd
	if !testing.expect(t, posix.renameat(fd, evidence, fd, "original") == .OK) do return
	unsealed: dd.Outcome
	missing, unsealed = inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
	testing.expect(t, missing == {} && unsealed.primary == .Identity && unsealed.cleanup == .None)

	// Reject wrong sealed headers even when the trailing checksum is updated.
	for offset in ([?]int{0, 21, 29, 37, 53, STAGE_METADATA_SIZE-1}) {
		bad := f.evidence
		bad[offset] ~= 1
		end := len(bad)-32
		if offset < end {
			digest := record_digest(bad[:end])
			copy(bad[end:], digest[:])
		}
		id: dd.Root_ID
		if !testing.expect_value(t, write_leaf(fd, evidence, 0o400, bad[:], &id), dd.Error.None) do return
		missing, unsealed = inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
		testing.expect(t, missing == {} && unsealed.primary == .Identity && unsealed.cleanup == .None)
		if !testing.expect(t, posix.unlinkat(fd, evidence, {}) == .OK) do return
	}

	// Each creation row must agree with the actual app even with a fresh checksum.
	for row in 0..<9 {
		for fault in 0..<3 {
			bad := f.evidence
			start := 21 + 16 + 48 + 49*row
			switch fault {
			case 0:
				for &b in bad[start:][:49] do b = 0
			case 1: bad[start+8] ~= 1 // different nonzero inode
			case 2: bad[start+16] = 3 // invalid stamp
			}
			end := len(bad)-32
			digest := record_digest(bad[:end])
			copy(bad[end:], digest[:])
			id: dd.Root_ID
			if !testing.expect_value(t, write_leaf(fd, evidence, 0o400, bad[:], &id), dd.Error.None) do return
			missing, unsealed = inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
			testing.expect(t, missing == {} && unsealed.primary == .Identity && unsealed.cleanup == .None)
			if !testing.expect(t, posix.unlinkat(fd, evidence, {}) == .OK) do return
		}
	}
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(fd, evidence, 0o400, f.evidence[:], &id), dd.Error.None) do return
	replaced, read := inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
	testing.expect(t, read == refusal(.None) && baseline_equal(&replaced, &replaced) && !baseline_equal(&original, &replaced))
	lease := Release_Source_Lease{current = proc(_: rawptr) -> dd.Error {return .None}}
	source, observed := read_release_source(ws, f.expected, lease, context.allocator)
	defer release_source_destroy(&source)
	testing.expect(t, observed == refusal(.None) && baseline_matches(&replaced, &source) && !baseline_matches(&original, &source))

	// The same bytes and pin on a new build inode cannot pay the first observation.
	body := mem.slice_to_bytes(f.image[.CLI][:])
	if !testing.expect_value(t, write_leaf(ws.directory.fd, "replacement", 0o755, body, &id), dd.Error.None) do return
	if !testing.expect(t, posix.renameat(ws.directory.fd, "replacement", f.build_fd, "noko") == .OK) do return
	changed: dd.Outcome
	missing, changed = inspect_release_baseline(ws, roots, &build, f.expected.bundle, context.allocator)
	testing.expect(t, missing == {} && changed.primary == .Identity && changed.cleanup == .None)
}

@(test)
release_baseline_inspection_rejects_each_missing_inventory_node :: proc(t: ^testing.T) {
	f: Baseline_Fixture
	defer baseline_fixture_close(t, &f)
	if !baseline_fixture_make(t, &f) do return
	ws := &f.roots[.Workspace]
	root := ws.directory.fd
	build_name := cstring(raw_data(f.build_leaf[:]))
	for leaf in ([?]cstring{build_name, BUILD_RECORD, "noko-app", "noko", "noko-storage"}) {
		parent := root if leaf == build_name else f.build_fd
		if !testing.expect(t, posix.renameat(parent, leaf, root, "omitted") == .OK) do return
		out, err := inspect_build_baseline(ws, f.expected.build, context.allocator)
		restored := posix.renameat(root, "omitted", parent, leaf)
		testing.expectf(t, restored == .OK && err.primary != .None && err.cleanup == .None && out == {},
		                "missing build entry %s: %v", string(leaf), err)
	}
	build, _, ok := baseline_fixture_inspect(t, &f)
	if !ok do return
	stage_name := cstring(raw_data(f.stage_leaf[:]))
	for leaf in ([?]cstring{
		stage_name, BUNDLE_RECORD, dd.BUNDLE_NAME, "Noko.app/Contents", "Noko.app/Contents/Info.plist",
		"Noko.app/Contents/MacOS", "Noko.app/Contents/MacOS/noko", "Noko.app/Contents/MacOS/noko-app",
		"Noko.app/Contents/MacOS/noko-storage", "Noko.app/Contents/Resources",
		"Noko.app/Contents/Resources/NokoAppIcon.icns",
	}) {
		parent := root if leaf == stage_name else f.stage_fd
		if !testing.expect(t, posix.renameat(parent, leaf, root, "omitted") == .OK) do return
		out, err := inspect_release_baseline(ws, baseline_fixture_roots(&f), &build, f.expected.bundle, context.allocator)
		restored := posix.renameat(root, "omitted", parent, leaf)
		testing.expectf(t, restored == .OK && err.primary != .None && err.cleanup == .None && out == {},
		                "missing stage entry %s: %v", string(leaf), err)
	}
	_, _, ok = baseline_fixture_inspect(t, &f)
	testing.expect(t, ok)
}

@(private = "file")
Baseline_Fault_Allocator :: struct {
	backing: mem.Allocator,
	calls, at: int,
	store: posix.FD,
	evidence: cstring,
	replaced: bool,
}

@(private = "file")
baseline_fault_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                  old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Baseline_Fault_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.at {
			if state.evidence == nil do return nil, .Out_Of_Memory
			state.replaced = posix.renameat(state.store, "replacement", state.store, state.evidence) == .OK
		}
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
release_baseline_unwinds_allocation_failures_and_rechecks_held_evidence :: proc(t: ^testing.T) {
	f: Baseline_Fixture
	defer baseline_fixture_close(t, &f)
	if !baseline_fixture_make(t, &f) do return
	ws := &f.roots[.Workspace]
	roots := baseline_fixture_roots(&f)
	state := Baseline_Fault_Allocator{backing = context.allocator}
	// lifetime: the allocator is used only during each synchronous inspection.
	allocator := mem.Allocator{procedure = baseline_fault_allocation, data = &state}
	build, read := inspect_build_baseline(ws, f.expected.build, allocator)
	if !testing.expect(t, read == refusal(.None) && state.calls > 0) do return
	build_calls := state.calls
	for at in 1..=build_calls {
		state.calls, state.at = 0, at
		out, err := inspect_build_baseline(ws, f.expected.build, allocator)
		testing.expect(t, err.primary == .Allocation && err.cleanup == .None && out == {})
	}
	state.calls, state.at = 0, 0
	_, read = inspect_release_baseline(ws, roots, &build, f.expected.bundle, allocator)
	if !testing.expect(t, read == refusal(.None) && state.calls > build_calls) do return
	for at in 1..=state.calls {
		state.calls, state.at = 0, at
		out, err := inspect_release_baseline(ws, roots, &build, f.expected.bundle, allocator)
		testing.expect(t, err.primary == .Allocation && err.cleanup == .None && out == {})
	}
	state.store = f.roots[.Owner].directory.fd
	state.evidence = cstring(raw_data(f.evidence_leaf[:]))
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(state.store, "replacement", 0o400, f.evidence[:], &id), dd.Error.None) do return
	// The bundle record allocates after the named evidence has been held.
	state.calls, state.at = 0, build_calls+1
	out, err := inspect_release_baseline(ws, roots, &build, f.expected.bundle, allocator)
	testing.expect(t, state.replaced && err.primary == .Identity && err.cleanup == .None && out == {})
}
