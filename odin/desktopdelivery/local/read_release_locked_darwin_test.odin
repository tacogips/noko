#+test

#+build darwin
package deliverylocal

import "base:runtime"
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
LOCKED_FIXTURE_VERSION :: "1.2.3-beta.2+offline"
@(private = "file")
LOCKED_FIXTURE_BUILD :: dd.ID{0 = 0x2f}
@(private = "file")
LOCKED_FIXTURE_STAGE :: dd.ID{15 = 0x53}

// Inert bytes with a Darwin arm64 header, macOS build version, the one dyld
// path and a bounded signature range. Tests never execute these bytes.
@(private = "file")
LOCKED_FIXTURE_IMAGE :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
locked_test_be32 :: proc(bytes: []u8, word: u32) {
	for i in 0..<4 do bytes[i] = u8(word >> uint(24 - i*8))
}

@(private = "file")
locked_test_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	locked_test_be32(out, u32(len(payload)))
	copy(out[4:8], name)
	copy(out[8:], payload)
	end := 8 + len(payload)
	locked_test_be32(out[end:], hash.crc32(out[4:end]))
	return end + 4
}

@(private = "file")
locked_test_icon :: proc(out: []u8) -> []u8 {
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
		locked_test_be32(header[:], side)
		locked_test_be32(header[4:], side)
		header[8] = 8
		at += locked_test_png_chunk(out[at:], "IHDR", header[:])
		at += locked_test_png_chunk(out[at:], "IDAT", compressed[:])
		at += locked_test_png_chunk(out[at:], "IEND", nil)
		locked_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	locked_test_be32(out[4:], u32(at))
	return out[:at]
}

@(private = "file")
Locked_Fixture_Root :: enum { Workspace, Owner, Source, Toolchain }

@(private = "file")
Locked_Fixture :: struct {
	path: string,
	roots: [Locked_Fixture_Root]Workspace,
	lease, build_fd, stage_fd: posix.FD,
	expected: Release_Source_Expected,
	build: dd.Build,
	argv: [dd.Role][16]string,
	compiler: [PATH_CAP]u8,
	output: [dd.Role][PATH_CAP+5]u8,
	icon: [64*1024]u8,
	creation: Stage_Creation,
}

@(private = "file")
locked_fixture_close :: proc(t: ^testing.T, f: ^Locked_Fixture) {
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
locked_fixture_root :: proc(f: ^Locked_Fixture, root: Locked_Fixture_Root) -> Release_Source_Root {
	dir := &f.roots[root].directory
	return {dir.id, string(dir.path[:dir.length])}
}

@(private = "file")
locked_fixture_build_record :: proc(t: ^testing.T, f: ^Locked_Fixture, build: ^dd.Build) -> (dd.Build_Pin, bool) {
	buffer: [4096]u8
	bytes := write_build_record(buffer[:], LOCKED_FIXTURE_BUILD, build)
	if !testing.expect(t, len(bytes) > 0) do return {}, false
	fd := posix.openat(f.build_fd, BUILD_RECORD, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, file_mode(0o600))
	if !testing.expect(t, fd >= 0) do return {}, false
	err := write_all(fd, bytes)
	closed := posix.close(fd)
	return {LOCKED_FIXTURE_BUILD, hash_bytes(bytes)}, testing.expect(t, err == .None && closed == .OK)
}

@(private = "file")
locked_fixture_stage :: proc(t: ^testing.T, f: ^Locked_Fixture, icon: []u8, images: [dd.Role][]u8) -> bool {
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
		if part.kind == .Executable do bytes = images[part.role]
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
	manifest := write_bundle_record(receipt[:], LOCKED_FIXTURE_STAGE, &bundle)
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(f.stage_fd, BUNDLE_RECORD, 0o600, manifest, &id), dd.Error.None) do return false
	f.expected.bundle = {LOCKED_FIXTURE_STAGE, hash_bytes(manifest)}
	f.expected.tree, f.expected.icon = bundle.tree_digest, hash_bytes(icon)
	err := stage_seal_metadata(workspace, f.stage_fd, dd.BUNDLE_NAME, f.expected.bundle, f.creation, &cleanup)
	return testing.expect(t, err == .None && cleanup == .None)
}

@(private = "file")
locked_fixture_make :: proc(t: ^testing.T, f: ^Locked_Fixture, large := false) -> bool {
	f.lease, f.build_fd, f.stage_fd = -1, -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp(string(tmp), "noko release locked-", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	names := [Locked_Fixture_Root]string{.Workspace = "spaced workspace", .Owner = "run owner",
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
	e.workspace, e.metadata_owner = locked_fixture_root(f, .Workspace), locked_fixture_root(f, .Owner)
	e.source, e.toolchain = locked_fixture_root(f, .Source), locked_fixture_root(f, .Toolchain)
	e.version, e.revision = LOCKED_FIXTURE_VERSION, "0123456789abcdef0123456789abcdef01234567"
	e.soko_revision, e.target = SOKO_BUILD_REVISION, "darwin-arm64"
	e.build_number, e.minimum_build_number = 93, 90
	e.source_digest, e.toolchain_digest = {0 = 101}, {0 = 102}
	e.dependencies = {{ "emaki", {0 = 1}}, {"hako-sqlite", {0 = 2}}, {"http-tls", {0 = 3}}, {"soko", {0 = 4}}}
	f.build = {version = e.version, build_number = e.build_number, revision = e.revision,
	           source = e.source_digest, compiler = e.toolchain_digest, mode = .Release, target = "darwin_arm64",
	           dependencies = e.dependencies[:]}
	build_leaf, stage_leaf: [64]u8
	build_name := pin_name("build-", LOCKED_FIXTURE_BUILD, &build_leaf)
	stage_name := pin_name("stage-", LOCKED_FIXTURE_STAGE, &stage_leaf)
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
	images: [dd.Role][]u8
	defer for bytes in images { if bytes != nil do delete(bytes) }
	for leaf, role in roles {
		header := LOCKED_FIXTURE_IMAGE
		header[26] = u32le(u32(role)+1)
		header_bytes := mem.slice_to_bytes(header[:])
		length := READ_IO_POLL_BYTES + 8192 if large && role == .CLI else len(header_bytes)
		bytes, allocated := make([]u8, length)
		if !testing.expect_value(t, allocated, nil) do return false
		images[role] = bytes
		copy(bytes, header_bytes)
		id: dd.Root_ID
		if !testing.expect_value(t, write_leaf(f.build_fd, leaf, 0o755, bytes, &id), dd.Error.None) do return false
		f.build.members[role] = {string(leaf), .Executable, role, 0o755, u64(len(bytes)), hash_bytes(bytes)}
		output := fmt.bprintf(f.output[role][:], "-out:%s/.build-2f000000000000000000000000000000/%s",
		                      e.workspace.path, string(leaf))
		f.argv[role] = {compiler, "build", role_sources[role], "-target:darwin_arm64", "-minimum-os-version:14.0",
		                "-thread-count:1", "-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
		                "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", role_vets[role],
		                "-o:speed", output, "-define:NOKO_VERSION=" + LOCKED_FIXTURE_VERSION}
		count := 16 if role == .CLI else 15
		e.arguments[role] = f.argv[role][:count]
		f.build.arguments[role] = f.argv[role][:count]
	}
	pin, written := locked_fixture_build_record(t, f, &f.build)
	if !written do return false
	e.build = pin
	icon := locked_test_icon(f.icon[:])
	if !testing.expect(t, len(icon) > 0) do return false
	return locked_fixture_stage(t, f, icon, images)
}

@(private = "file")
Locked_Read_Trace :: struct {
	ticks, stop_at, forces: int,
	force_stop: bool,
	lease_calls, lease_fail_at: int,
	lease_ticks: [3]int,
	drop_owner_lease: ^posix.FD,
}

@(private = "file")
locked_read_tick :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	trace := cast(^Locked_Read_Trace)data
	trace.ticks += 1
	if force && units == 0 do trace.forces += 1
	if trace.ticks == trace.stop_at || (force && trace.force_stop) do return .Timeout
	return .None
}

@(private = "file")
locked_read_lease :: proc(data: rawptr) -> dd.Error {
	trace := cast(^Locked_Read_Trace)data
	trace.lease_calls += 1
	if trace.lease_calls <= len(trace.lease_ticks) do trace.lease_ticks[trace.lease_calls-1] = trace.ticks
	if trace.lease_calls == trace.lease_fail_at do return .Cancelled
	if trace.lease_calls == 3 && trace.drop_owner_lease != nil {
		fd := trace.drop_owner_lease^
		trace.drop_owner_lease^ = -1
		if posix.close(fd) != .OK do return .IO
	}
	return .None
}

@(private = "file")
locked_read_fixture :: proc(f: ^Locked_Fixture, trace: ^Locked_Read_Trace,
                             allocator: mem.Allocator) -> (Release_Source, dd.Outcome) {
	// lifetime: both callbacks borrow the same trace only during the read.
	return read_release_source_checked(&f.roots[.Workspace], f.expected,
	                                   {trace, locked_read_lease}, allocator, {trace, locked_read_tick})
}

@(private = "file")
locked_expect_empty :: proc(t: ^testing.T, out: ^Release_Source, result: dd.Outcome,
                             primary: dd.Error, cleanup := dd.Error.None) {
	defer release_source_destroy(out)
	want := refusal(primary)
	want.cleanup = cleanup
	if cleanup != .None do want.decision, want.publication = .Recovery_Required, .Recovery_Required
	testing.expect_value(t, result, want)
	testing.expect(t, out.build == {} && out.bundle == {} && out.description == {} &&
	                 out.target == "" && out.revision == {} && out.allocator.procedure == nil,
	                 "failed read exposed a partial snapshot")
	for bytes in out.files do testing.expect(t, bytes == nil)
}

@(private = "file")
locked_expect_unlocked :: proc(t: ^testing.T, ws: ^Workspace) {
	lock, err := work_lock(ws)
	testing.expect_value(t, err, dd.Error.None)
	if lock >= 0 do testing.expect_value(t, close_fd(lock), dd.Error.None)
}

@(test)
read_release_locked_native_large_snapshot_and_forced_stop :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f, true) do return
	legacy_trace: Locked_Read_Trace
	ws := &f.roots[.Workspace]
	legacy, legacy_result := read_release_source(ws, f.expected, {&legacy_trace, locked_read_lease}, context.allocator)
	defer release_source_destroy(&legacy)
	if !testing.expect_value(t, legacy_result, refusal(.None)) do return
	trace: Locked_Read_Trace
	got, result := locked_read_fixture(&f, &trace, context.allocator)
	defer release_source_destroy(&got)
	if !testing.expect_value(t, result, legacy_result) do return
	testing.expect(t, trace.lease_calls == 3 && legacy_trace.lease_calls == 3 && trace.forces > 1)
	testing.expect(t, got.build == f.expected.build && got.bundle == f.expected.bundle &&
	                 got.target == legacy.target && got.revision == legacy.revision)
	testing.expect_value(t, got.description, legacy.description)
	testing.expect(t, release_source_same_continuity(&legacy, &got))
	for part, i in install_layout {
		testing.expect(t, slice.equal(got.files[i], legacy.files[i]))
		if part.kind == .Executable && part.role == .CLI {
			testing.expect_value(t, len(got.files[i]), READ_IO_POLL_BYTES + 8192)
		}
	}
	stopped := Locked_Read_Trace{force_stop = true}
	empty, denied := locked_read_fixture(&f, &stopped, context.allocator)
	locked_expect_empty(t, &empty, denied, .Timeout)
	testing.expect(t, stopped.forces == 1 && stopped.lease_calls == 1 && stopped.ticks < trace.ticks)
	locked_expect_unlocked(t, ws)
}

@(test)
read_release_locked_native_progress_and_lease_cuts :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f) do return
	trace: Locked_Read_Trace
	first, accepted := locked_read_fixture(&f, &trace, context.allocator)
	release_source_destroy(&first)
	if !testing.expect(t, accepted == refusal(.None) && trace.lease_calls == 3 &&
	                     trace.lease_ticks[0] < trace.lease_ticks[1] &&
	                     trace.lease_ticks[1] < trace.lease_ticks[2] &&
	                     trace.lease_ticks[2] < trace.ticks-1) {return}

	cut_points := [?]int{
		1, trace.lease_ticks[0], trace.lease_ticks[0]+1,
		trace.lease_ticks[1]-1, trace.lease_ticks[1], trace.lease_ticks[1]+1,
		trace.lease_ticks[2], trace.lease_ticks[2]+1, trace.ticks-1, trace.ticks,
	}
	for cut in cut_points {
		state := Locked_Read_Trace{stop_at = cut}
		got, denied := locked_read_fixture(&f, &state, context.allocator)
		locked_expect_empty(t, &got, denied, .Timeout)
		testing.expect_value(t, state.ticks, cut)
		lease_calls := 0
		for tick in trace.lease_ticks {
			if tick < cut do lease_calls += 1
		}
		testing.expect_value(t, state.lease_calls, lease_calls)
		locked_expect_unlocked(t, &f.roots[.Workspace])
	}
	for lease_cut in 1..=3 {
		state := Locked_Read_Trace{lease_fail_at = lease_cut}
		got, denied := locked_read_fixture(&f, &state, context.allocator)
		locked_expect_empty(t, &got, denied, .Cancelled)
		testing.expect_value(t, state.ticks, trace.lease_ticks[lease_cut-1])
		testing.expect_value(t, state.lease_calls, lease_cut)
	}
	// Refusing final custody independently of all lease callbacks proves
	// that a successful last lease cannot substitute for the final probe.
	lost := Locked_Read_Trace{drop_owner_lease = &f.lease}
	got, denied := locked_read_fixture(&f, &lost, context.allocator)
	locked_expect_empty(t, &got, denied, .Authority)
	testing.expect(t, lost.lease_calls == 3 && lost.ticks < trace.ticks)
	locked_expect_unlocked(t, &f.roots[.Workspace])
}

@(test)
read_release_locked_native_argument_and_pin_order :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f) do return
	ws := &f.roots[.Workspace]
	trace: Locked_Read_Trace
	lease := Release_Source_Lease{&trace, locked_read_lease}
	allocator := context.allocator
	for first in ([?]dd.Error{.Authority, .Allocation, .Pin, .Invalid}) {
		request := f.expected
		owner := ws
		a := allocator
		#partial switch first {
		case .Authority: owner = nil
		case .Allocation: a = {}
		case .Pin: request.build = {}
		case .Invalid: // Valid original arguments with missing progress.
		case: unreachable()
		}
		got, denied := read_release_source_checked(owner, request, lease, a, {})
		locked_expect_empty(t, &got, denied, first)
	}
	testing.expect_value(t, trace.lease_calls, 0)

	lock, locked := work_lock(ws)
	if !testing.expect_value(t, locked, dd.Error.None) do return
	busy, denied := locked_read_fixture(&f, &trace, allocator)
	locked_expect_empty(t, &busy, denied, .Busy)
	testing.expect_value(t, close_fd(lock), dd.Error.None)
	testing.expect_value(t, trace.lease_calls, 0)

	f.expected.build.digest[0] ~= 1
	bad_pin, pin_result := locked_read_fixture(&f, &trace, allocator)
	locked_expect_empty(t, &bad_pin, pin_result, .Pin)
	testing.expect_value(t, trace.lease_calls, 1)
	locked_expect_unlocked(t, ws)
}

@(test)
read_release_locked_native_stage_record_refusal :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f) do return
	fd := posix.openat(f.stage_fd, BUNDLE_RECORD, {.WRONLY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	bad_prefix := [?]u8{0xff}
	written := write_all(fd, bad_prefix[:])
	closed := close_fd(fd)
	if !testing.expect(t, written == .None && closed == .None) do return

	trace: Locked_Read_Trace
	state := Release_Observe_Allocation{base = context.allocator}
	// lifetime: the allocator state outlives the read and snapshot check.
	got, denied := locked_read_fixture(&f, &trace, {release_observe_test_allocate, &state})
	locked_expect_empty(t, &got, denied, .Pin)
	testing.expect_value(t, trace.lease_calls, 1)
	// The held build and stage inventories use a bitmask, and creation
	// evidence uses stack storage. After the build record and CLI, App and
	// Storage image reads, open_staged independently inventories the stage.
	// That inventory allocates one vector and clones the app and record names.
	// The manifest read closes its leaf before parsing; the digest mismatch
	// stops the read before tree inspection, version cloning or revalidation.
	expected_allocations :: 1 + 3 + (1 + 2) + 1
	testing.expect_value(t, state.calls, expected_allocations)
	testing.expect_value(t, state.frees, state.calls)
	locked_expect_unlocked(t, &f.roots[.Workspace])
}

@(test)
read_release_locked_native_allocator_and_cleanup_matrix :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f) do return
	state := Release_Observe_Allocation{base = context.allocator}
	// lifetime: the allocator's state outlives each read and any snapshot.
	allocator := mem.Allocator{release_observe_test_allocate, &state}
	trace: Locked_Read_Trace
	got, result := locked_read_fixture(&f, &trace, allocator)
	release_source_destroy(&got)
	if !testing.expect(t, result == refusal(.None) && state.calls > 6 && state.calls == state.frees) do return
	total, ticks, first_lease := state.calls, trace.ticks, trace.lease_ticks[0]

	for cut in 1..=total {
		state = {base = context.allocator, fail_at = cut}
		trace = {}
		empty, denied := locked_read_fixture(&f, &trace, allocator)
		locked_expect_empty(t, &empty, denied, .Allocation)
		testing.expect(t, state.calls == cut && state.frees == cut-1 && trace.ticks < ticks)
	}
	for primary in ([?]dd.Error{.None, .Timeout, .Pin}) {
		state = {base = context.allocator, fail_free = true}
		trace = {}
		pin := f.expected.build
		if primary == .Timeout {
			// Find the attempt boundary for the second allocation.
			// Veto there with the first allocation still owned.
			probe := Release_Observe_Allocation{base = context.allocator, fail_at = 2}
			probe_trace: Locked_Read_Trace
			empty, denied := locked_read_fixture(&f, &probe_trace, {release_observe_test_allocate, &probe})
			locked_expect_empty(t, &empty, denied, .Allocation)
			trace.stop_at = probe_trace.ticks
			if !testing.expect(t, trace.stop_at > first_lease && probe.frees == 1) do return
		}
		if primary == .Pin do f.expected.build.digest[0] ~= 1
		empty, denied := locked_read_fixture(&f, &trace, allocator)
		f.expected.build = pin
		locked_expect_empty(t, &empty, denied, primary, .Recovery_Required)
		testing.expect(t, state.frees == state.calls && state.frees > 0 && trace.ticks < ticks)
		if primary == .Timeout do testing.expect_value(t, trace.ticks, trace.stop_at)
		locked_expect_unlocked(t, &f.roots[.Workspace])
	}
}

@(private = "file")
Locked_Final_Free :: struct {
	allocator: Release_Observe_Allocation,
	fail_at: int,
	ticks_at_failure: int,
	trace: ^Locked_Read_Trace,
}

@(private = "file")
locked_fail_final_free :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]u8, mem.Allocator_Error) {
	state := cast(^Locked_Final_Free)data
	bytes, err := release_observe_test_allocate(&state.allocator, mode, size, alignment, old, old_size, loc)
	if mode == .Free && err == nil && state.allocator.frees == state.fail_at {
		state.ticks_at_failure = state.trace.ticks
		return nil, .Invalid_Pointer
	}
	return bytes, err
}

@(test)
read_release_locked_native_final_free_discards_complete_snapshot :: proc(t: ^testing.T) {
	f: Locked_Fixture
	defer locked_fixture_close(t, &f)
	if !locked_fixture_make(t, &f) do return
	trace: Locked_Read_Trace
	state := Locked_Final_Free{allocator = {base = context.allocator}, trace = &trace}
	// lifetime: the allocator borrows trace and state through both reads
	// and destruction of any returned snapshot.
	allocator := mem.Allocator{locked_fail_final_free, &state}
	baseline, accepted := locked_read_fixture(&f, &trace, allocator)
	defer release_source_destroy(&baseline)
	if !testing.expect_value(t, accepted, refusal(.None)) do return
	// Measure frees before ownership transfers to the caller. The last is
	// the scratch build record, after continuity and before descriptor close.
	free_cut, final_tick := state.allocator.frees, trace.ticks
	if !testing.expect(t, free_cut > 0) do return
	release_source_destroy(&baseline)
	total := state.allocator.frees
	trace = {}
	state.allocator = {base = context.allocator}
	state.fail_at = free_cut
	got, denied := locked_read_fixture(&f, &trace, allocator)
	locked_expect_empty(t, &got, denied, .None, .Recovery_Required)
	testing.expect_value(t, trace.lease_calls, 3)
	testing.expect_value(t, trace.ticks, final_tick)
	testing.expect_value(t, trace.ticks, state.ticks_at_failure)
	testing.expect_value(t, state.allocator.frees, total)
	locked_expect_unlocked(t, &f.roots[.Workspace])
}
