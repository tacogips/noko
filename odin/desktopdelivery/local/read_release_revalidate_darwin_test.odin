#+test

#+build darwin
package deliverylocal

import "core:compress/deflate"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd ".."

// Inert bytes with a Darwin arm64 header, macOS build version, the one dyld
// path and a bounded signature range. Tests never execute these bytes.
@(private = "file")
REVALIDATION_IMAGE :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
revalidation_test_be32 :: proc(bytes: []u8, word: u32) {
	for i in 0..<4 do bytes[i] = u8(word >> uint(24 - i*8))
}

@(private = "file")
revalidation_test_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	revalidation_test_be32(out, u32(len(payload)))
	copy(out[4:8], name)
	copy(out[8:], payload)
	end := 8 + len(payload)
	revalidation_test_be32(out[end:], hash.crc32(out[4:end]))
	return end + 4
}

@(private = "file")
revalidation_test_icon :: proc(out: []u8) -> []u8 {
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
		revalidation_test_be32(header[:], side)
		revalidation_test_be32(header[4:], side)
		header[8] = 8
		at += revalidation_test_png_chunk(out[at:], "IHDR", header[:])
		at += revalidation_test_png_chunk(out[at:], "IDAT", compressed[:])
		at += revalidation_test_png_chunk(out[at:], "IEND", nil)
		revalidation_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	revalidation_test_be32(out[4:], u32(at))
	return out[:at]
}

@(private = "file")
Revalidation_Fixture :: struct {
	path: string,
	workspace, owner: Workspace,
	read: Release_Source_Read,
	expected: Release_Source_Expected,
	creation: Stage_Creation,
	evidence: [STAGE_METADATA_SIZE]u8,
	manifest: [4096]u8,
	manifest_size: int,
	build_bytes: [3]u8,
	image: [27]u32le,
	plist: [4096]u8,
	icon: [64*1024]u8,
	source: Release_Source,
}

@(private = "file")
revalidation_fixture_destroy :: proc(t: ^testing.T, f: ^Revalidation_Fixture) {
	release_close_read(&f.read)
	testing.expect_value(t, f.read.cleanup, dd.Error.None)
	testing.expect_value(t, workspace_close(&f.workspace), dd.Error.None)
	testing.expect_value(t, workspace_close(&f.owner), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		testing.expect_value(t, delete(f.path), nil)
	}
}

// The descriptors and byte spans borrow this fixture until its teardown.
// Synthetic executables only pass through the local validators as bytes.
@(private = "file")
revalidation_fixture_make :: proc(t: ^testing.T, f: ^Revalidation_Fixture) -> bool {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp(string(tmp), "noko release revalidate-", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	parent, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	defer testing.expect_value(t, os.close(parent), nil)
	for leaf, i in ([?]cstring{"workspace", "metadata owner"}) {
		id: dd.Root_ID
		dir, created := create_dir(posix.FD(os.fd(parent)), leaf, &id)
		if !testing.expect_value(t, created, dd.Error.None) do return false
		defer testing.expect_value(t, close_fd(dir.fd), dd.Error.None)
		slot := &f.workspace if i == 0 else &f.owner
		err: dd.Error
		slot^, err = workspace_open(dir.fd, id)
		if !testing.expect_value(t, err, dd.Error.None) do return false
	}
	if !testing.expect_value(t, workspace_bind_stage_metadata(&f.workspace, &f.owner), dd.Error.None) do return false
	d := &f.workspace.directory
	f.expected.workspace.id = d.id
	f.expected.bundle.generation = {0 = 0x51}
	name: [64]u8
	stage_name := pin_name("stage-", f.expected.bundle.generation, &name)
	id: dd.Root_ID
	box, created := create_dir(d.fd, stage_name, &id)
	if !testing.expect_value(t, created, dd.Error.None) do return false
	defer testing.expect_value(t, close_fd(box.fd), dd.Error.None)
	cleanup: dd.Error
	dirs: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in dirs do fd = -1
	defer {
		#reverse for fd in dirs {
			if fd >= 0 do testing.expect_value(t, close_fd(fd), dd.Error.None)
		}
	}
	err: dd.Error
	dirs[0], err = stage_create_directory(box.fd, dd.BUNDLE_NAME, id.device, &f.creation, 0, &cleanup)
	if !testing.expect(t, err == .None && cleanup == .None) do return false

	bundle := dd.Bundle{version = "1.2.3", build_number = 45, build_digest = {0 = 1}, members = BUNDLE_LAYOUT}
	plist := transmute([]u8)render_plist(bundle.version, bundle.build_number, f.plist[:])
	icon := revalidation_test_icon(f.icon[:])
	if !testing.expect(t, len(icon) > 0) do return false
	f.image = REVALIDATION_IMAGE
	for part, i in install_layout {
		dir := dirs[part.parent+1]
		if part.kind == .Directory {
			dirs[i+1], err = stage_create_directory(dir, part.name, id.device, &f.creation, i+1, &cleanup)
		} else {
			bytes := mem.slice_to_bytes(f.image[:])
			if part.kind == .Plist do bytes = plist
			if part.kind == .Icon do bytes = icon
			f.source.files[i] = bytes
			bundle.members[i].length = u64(len(bytes))
			bundle.members[i].digest = hash_bytes(bytes)
			err = stage_write_member(dir, part.name, id.device, bundle.members[i].mode, bytes, &f.creation, i+1, &cleanup)
		}
		if !testing.expect(t, err == .None && cleanup == .None) do return false
	}
	for fd in dirs {
		if fd >= 0 && !testing.expect_value(t, posix.fchmod(fd, file_mode(0o755)), posix.result.OK) do return false
	}
	bundle.tree_digest = tree_digest(&bundle)
	bytes := write_bundle_record(f.manifest[:], f.expected.bundle.generation, &bundle)
	if !testing.expect(t, len(bytes) > 0) do return false
	f.manifest_size = len(bytes)
	f.expected.bundle.digest = hash_bytes(bytes)
	if !testing.expect_value(t, write_leaf(box.fd, BUNDLE_RECORD, 0o600, bytes, &id), dd.Error.None) do return false
	err = stage_seal_metadata(&f.workspace, box.fd, dd.BUNDLE_NAME, f.expected.bundle, f.creation, &cleanup)
	if !testing.expect(t, err == .None && cleanup == .None) do return false

	build, built := create_dir(d.fd, "build-fixture", &id)
	if !testing.expect_value(t, built, dd.Error.None) do return false
	defer testing.expect_value(t, close_fd(build.fd), dd.Error.None)
	f.build_bytes = {2, 4, 6}
	if !testing.expect_value(t, write_leaf(build.fd, BUILD_RECORD, 0o600, f.build_bytes[:], &id), dd.Error.None) do return false
	for part, i in install_layout {
		if part.kind != .Executable do continue
		if !testing.expect_value(t, write_leaf(build.fd, part.name, 0o755, f.source.files[i], &id), dd.Error.None) do return false
	}

	r := &f.read
	device := d.id.device
	// Capture the independent held observations before exercising either
	// checked composite. Each success hands ownership to the fixture.
	err = release_open_node(&r.build_box, d.fd, "build-fixture", DIR_MODE | 0o700, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	err = release_open_node(&r.build_record, r.build_box.fd, BUILD_RECORD, FILE_MODE | 0o600, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	for part in install_layout {
		if part.kind != .Executable do continue
		err = release_open_node(&r.images[part.role], r.build_box.fd, part.name, part.mode, device, &r.cleanup)
		if !testing.expect_value(t, err, dd.Error.None) do return false
	}
	evidence_name: [64]u8
	sealed := pin_name("stage-metadata-", f.expected.bundle.generation, &evidence_name)
	err = release_open_node(&r.evidence, f.owner.directory.fd, sealed, FILE_MODE | 0o400, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	if !testing.expect_value(t, read_exact(r.evidence.fd, f.evidence[:], 0), dd.Error.None) do return false
	err = release_open_node(&r.stage_box, d.fd, stage_name, DIR_MODE | 0o700, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	err = release_open_node(&r.bundle_record, r.stage_box.fd, BUNDLE_RECORD, FILE_MODE | 0o600, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	err = release_open_node(&r.app[0], r.stage_box.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, device, &r.cleanup)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	for part, i in install_layout {
		err = release_open_node(&r.app[i+1], r.app[part.parent+1].fd, part.name, part.mode, device, &r.cleanup)
		if !testing.expect_value(t, err, dd.Error.None) do return false
	}
	return true
}

@(private = "file")
Revalidation_Trace :: struct {
	ticks, stop_at, lease_calls, lease_tick: int,
	lease_error: dd.Error,
	lease_cleanup: dd.Error,
	io: ^Read_IO_Check,
}

@(private = "file")
revalidation_test_tick :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	trace := cast(^Revalidation_Trace)data
	trace.ticks += 1
	return .Timeout if trace.ticks == trace.stop_at else .None
}

@(private = "file")
revalidation_test_lease :: proc(data: rawptr) -> dd.Error {
	trace := cast(^Revalidation_Trace)data
	trace.lease_calls += 1
	trace.lease_tick = trace.ticks
	read_io_cleanup(trace.io, true, trace.lease_cleanup)
	return trace.lease_error
}

@(private = "file")
revalidation_test_bind :: proc(trace: ^Revalidation_Trace, io: ^Read_IO_Check, progress: ^Read_Progress_Check) {
	// lifetime: the synthetic callbacks borrow this trace and latch only
	// while the fixture calls the two synchronous readers.
	progress^ = read_progress_begin({trace, revalidation_test_tick})
	io^ = {progress = progress}
	trace.io = io
}

@(test)
read_release_revalidation_native_parity_and_shared_stop :: proc(t: ^testing.T) {
	f: Revalidation_Fixture
	defer revalidation_fixture_destroy(t, &f)
	if !revalidation_fixture_make(t, &f) do return
	allocator := context.allocator
	legacy_fd, legacy, legacy_result := open_staged(&f.workspace, f.expected.bundle, allocator)
	defer {
		if legacy_fd >= 0 do testing.expect_value(t, close_fd(legacy_fd), dd.Error.None)
		if legacy != nil do testing.expect_value(t, delete(legacy, allocator), nil)
	}
	if !testing.expect(t, legacy_result.primary == .None && legacy_result.cleanup == .None && legacy_fd >= 0) do return
	trace: Revalidation_Trace
	io: Read_IO_Check
	progress: Read_Progress_Check
	revalidation_test_bind(&trace, &io, &progress)
	lease := Release_Source_Lease{&trace, revalidation_test_lease}
	manifest, opened := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
	defer if manifest != nil do testing.expect_value(t, delete(manifest, allocator), nil)
	if !testing.expect_value(t, opened, Read_IO_Failure{}) do return
	testing.expect(t, slice.equal(manifest, legacy) && slice.equal(manifest, f.manifest[:f.manifest_size]))
	stage_ticks := trace.ticks
	clean := release_revalidate_checked(&f.read, &f.expected, &f.creation, f.build_bytes[:], manifest, f.evidence[:], &f.source, lease, &io)
	if !testing.expect_value(t, clean, Read_IO_Failure{}) do return
	testing.expect_value(t, trace.lease_calls, 1)
	lease_tick, end_tick := trace.lease_tick, trace.ticks
	if !testing.expect(t, 2 < stage_ticks && stage_ticks < lease_tick && lease_tick < end_tick) do return

	for cut in ([?]int{1, stage_ticks / 2, stage_ticks, stage_ticks + 1, lease_tick, lease_tick + 1, end_tick}) {
		trace = {stop_at = cut}
		revalidation_test_bind(&trace, &io, &progress)
		got, stage_failure := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
		defer if got != nil do testing.expect_value(t, delete(got, allocator), nil)
		testing.expect_value(t, stage_failure, Read_IO_Failure{primary = .Timeout} if cut <= stage_ticks else {})
		testing.expect(t, (got == nil) == (cut <= stage_ticks))
		// An already stopped latch wins even over the nil manifest from
		// the refused stage. The lease is unreachable until the final walk.
		failure := release_revalidate_checked(&f.read, &f.expected, &f.creation, f.build_bytes[:], got, f.evidence[:], &f.source, lease, &io)
		testing.expect_value(t, failure, Read_IO_Failure{primary = .Timeout})
		testing.expect_value(t, trace.ticks, cut)
		testing.expect_value(t, trace.lease_calls, 1 if cut > lease_tick else 0)
	}
}

@(test)
read_release_revalidation_native_raw_bytes_and_lease_order :: proc(t: ^testing.T) {
	f: Revalidation_Fixture
	defer revalidation_fixture_destroy(t, &f)
	if !revalidation_fixture_make(t, &f) do return
	trace: Revalidation_Trace
	io: Read_IO_Check
	progress: Read_Progress_Check
	lease := Release_Source_Lease{&trace, revalidation_test_lease}
	type :: enum { Build, Manifest, Evidence, Creation, Plist, Lease, Lease_Cleanup, Lease_Both }
	for defect in type {
		trace = {}
		revalidation_test_bind(&trace, &io, &progress)
		build, manifest, evidence := f.build_bytes[:], f.manifest[:f.manifest_size], f.evidence[:]
		creation := f.creation
		// Each byte fault changes only caller-owned expectations. All
		// descriptors and the sealed fixture remain untouched.
		bad_build := f.build_bytes
		bad_manifest := f.manifest
		bad_evidence := f.evidence
		bad_plist := f.plist
		old_plist: []u8
		plist_index: int
		for part, i in install_layout {
			if part.kind == .Plist {
				plist_index = i
				old_plist = f.source.files[i]
				break
			}
		}
		want := Read_IO_Failure{primary = .Identity}
		switch defect {
		case .Build:
			bad_build[0] ~= 1
			build = bad_build[:]
		case .Manifest:
			bad_manifest[len(manifest)-1] ~= 1
			manifest = bad_manifest[:len(manifest)]
		case .Evidence:
			bad_evidence[len(evidence)-1] ~= 1
			evidence = bad_evidence[:]
		case .Creation:
			creation.nodes[len(creation.nodes)-1].id.inode ~= 1
		case .Plist:
			bad_plist[0] ~= 1
			f.source.files[plist_index] = bad_plist[:len(old_plist)]
		case .Lease:
			trace.lease_error = .Authority
			want = {primary = .Authority}
		case .Lease_Cleanup:
			trace.lease_cleanup = .Recovery_Required
			want = {cleanup = .Recovery_Required}
		case .Lease_Both:
			trace.lease_error, trace.lease_cleanup = .Cancelled, .Recovery_Required
			want = {.Cancelled, .Recovery_Required}
		}
		got := release_revalidate_checked(&f.read, &f.expected, &creation, build, manifest, evidence, &f.source, lease, &io)
		f.source.files[plist_index] = old_plist
		testing.expect_value(t, got, want)
		calls_lease := defect >= .Lease
		testing.expect_value(t, trace.lease_calls, 1 if calls_lease else 0)
		if calls_lease do testing.expect_value(t, trace.ticks, trace.lease_tick)
		stopped := trace.ticks
		next, failure := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, context.allocator, &io)
		testing.expect(t, next == nil && failure == want)
		if next != nil do testing.expect_value(t, delete(next), nil)
		testing.expect_value(t, trace.ticks, stopped)
	}
}

// Model a failed close report after releasing the real fd. This static
// specialization stays in the fixture and performs no progress callback.
@(private = "file")
revalidation_test_close_fault :: proc(fd: posix.FD) -> dd.Error {
	release_revalidation_close(fd)
	return .IO
}

@(test)
read_release_revalidation_native_allocation_and_close_precedence :: proc(t: ^testing.T) {
	f: Revalidation_Fixture
	defer revalidation_fixture_destroy(t, &f)
	if !revalidation_fixture_make(t, &f) do return
	trace: Revalidation_Trace
	io: Read_IO_Check
	progress: Read_Progress_Check
	lease := Release_Source_Lease{&trace, revalidation_test_lease}
	a := Release_Observe_Allocation{base = context.allocator}
	allocator := mem.Allocator{release_observe_test_allocate, &a}
	revalidation_test_bind(&trace, &io, &progress)
	manifest, success := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
	if manifest != nil do testing.expect_value(t, delete(manifest, allocator), nil)
	if !testing.expect_value(t, success, Read_IO_Failure{}) do return
	testing.expect_value(t, a.calls, a.frees)
	allocation_sites := a.calls
	for site in 1..=allocation_sites {
		a.calls, a.frees, a.fail_at = 0, 0, site
		trace = {}
		revalidation_test_bind(&trace, &io, &progress)
		bytes, failure := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
		testing.expect(t, bytes == nil && failure == {primary = .Allocation})
		if bytes != nil do testing.expect_value(t, delete(bytes, allocator), nil)
		testing.expect_value(t, a.calls, site)
		testing.expect_value(t, a.frees, site - 1)
	}
	for wrong in ([?]bool{false, true}) {
		trace = {}
		revalidation_test_bind(&trace, &io, &progress)
		creation := f.creation
		if wrong do creation.nodes[0].id.inode ~= 1
		a.calls, a.frees, a.fail_at = 0, 0, 0
		bytes, err := release_open_stage_impl(&f.workspace, &f.expected, &f.read, &creation, allocator, &io, true, revalidation_test_close_fault)
		primary := dd.Error.Identity if wrong else .None
		testing.expect_value(t, err, primary)
		testing.expect(t, bytes == nil)
		if bytes != nil do testing.expect_value(t, delete(bytes, allocator), nil)
		testing.expect_value(t, a.calls, a.frees)
		want := Read_IO_Failure{primary, .IO}
		ticks := trace.ticks
		failure := release_revalidate_checked(&f.read, &f.expected, &f.creation, f.build_bytes[:], nil, f.evidence[:], &f.source, lease, &io)
		testing.expect_value(t, failure, want)
		testing.expect(t, trace.ticks == ticks && trace.lease_calls == 0)

		trace = {}
		revalidation_test_bind(&trace, &io, &progress)
		err = release_revalidate_impl(&f.read, &f.expected, &creation, f.build_bytes[:], f.manifest[:f.manifest_size],
		                               f.evidence[:], &f.source, lease, &io, true, revalidation_test_close_fault)
		testing.expect_value(t, err, primary)
		testing.expect_value(t, read_io_failure(&io), want)
		testing.expect_value(t, trace.lease_calls, 0)
	}
	// A correctly pinned staged reader cannot substitute for currency of
	// the first held box. A different first witness refuses the open.
	trace = {}
	revalidation_test_bind(&trace, &io, &progress)
	inode := f.read.stage_box.node.stat.st_ino
	f.read.stage_box.node.stat.st_ino ~= 1
	mismatched, identity_failure := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
	f.read.stage_box.node.stat.st_ino = inode
	testing.expect(t, mismatched == nil && identity_failure == {primary = .Identity})
	if mismatched != nil do testing.expect_value(t, delete(mismatched, allocator), nil)

	// An existing cleanup error takes precedence over new validation and
	// survives into the next checked helper without manufacturing a primary.
	trace = {}
	revalidation_test_bind(&trace, &io, &progress)
	f.read.cleanup = .Recovery_Required
	bytes, failure := release_open_stage_checked(&f.workspace, &f.expected, &f.read, &f.creation, allocator, &io)
	f.read.cleanup = .None
	testing.expect(t, bytes == nil && failure == {cleanup = .Recovery_Required})
	if bytes != nil do testing.expect_value(t, delete(bytes, allocator), nil)
	failure = release_revalidate_checked(&f.read, &f.expected, &f.creation, nil, nil, nil, nil, lease, &io)
	testing.expect_value(t, failure, Read_IO_Failure{cleanup = .Recovery_Required})
	testing.expect(t, trace.ticks == 0 && trace.lease_calls == 0)
}

@(private = "file")
Revalidation_Drift :: struct {
	trace: ^Revalidation_Trace,
	parent: posix.FD,
	leaf: cstring,
	removed: bool,
}

@(private = "file")
revalidation_test_drift :: proc(data: rawptr) -> dd.Error {
	drift := cast(^Revalidation_Drift)data
	drift.trace.lease_calls += 1
	drift.trace.lease_tick = drift.trace.ticks
	drift.removed = posix.unlinkat(drift.parent, drift.leaf, {}) == .OK
	return .None if drift.removed else .IO
}

@(test)
read_release_revalidation_native_checks_nodes_after_lease :: proc(t: ^testing.T) {
	f: Revalidation_Fixture
	defer revalidation_fixture_destroy(t, &f)
	if !revalidation_fixture_make(t, &f) do return
	trace: Revalidation_Trace
	io: Read_IO_Check
	progress: Read_Progress_Check
	revalidation_test_bind(&trace, &io, &progress)
	drift := Revalidation_Drift{trace = &trace, parent = f.read.evidence.parent, leaf = release_node_leaf(&f.read.evidence)}
	lease := Release_Source_Lease{&drift, revalidation_test_drift}
	failure := release_revalidate_checked(&f.read, &f.expected, &f.creation, f.build_bytes[:], f.manifest[:f.manifest_size],
	                                      f.evidence[:], &f.source, lease, &io)
	testing.expect_value(t, failure, Read_IO_Failure{primary = .Identity})
	testing.expect(t, drift.removed && trace.lease_calls == 1 && trace.ticks > trace.lease_tick)
	stat: posix.stat_t
	testing.expect_value(t, posix.fstat(f.read.evidence.fd, &stat), posix.result.OK)
	stopped := trace.ticks
	testing.expect_value(t, release_close_read_checked(&f.read, &io), failure)
	testing.expect_value(t, f.read, Release_Source_Read{})
	testing.expect_value(t, trace.ticks, stopped)
}
