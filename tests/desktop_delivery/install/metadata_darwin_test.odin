#+build darwin
package delivery_install_test

import "core:crypto/sha2"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"

STATE_CUSTODY_OFFSET :: posix.off_t(40)
FIXTURE_ATTR :: "local.noko.fixture"
FIXTURE_PROVENANCE :: "com.apple.provenance\x00"

Raw_Metadata :: struct {
	id: dd.Root_ID,
	listed: int,
	value_size: int,
	value: [4096]u8,
}

fixture_raw_metadata :: proc(t: ^testing.T, fd: posix.FD) -> Raw_Metadata {
	result := Raw_Metadata{id = id(fd)}
	names: [128]u8
	result.listed = fixture_list_xattrs(i32(fd), raw_data(names[:]), len(names), 0)
	if !testing.expect(t, result.listed == 0 || result.listed == len(FIXTURE_PROVENANCE)) do return {}
	result.value_size = fixture_get_xattr(i32(fd), "com.apple.provenance", raw_data(result.value[:]), len(result.value), 0, 0)
	why := posix.errno()
	if result.listed == 0 {
		testing.expect(t, result.value_size == -1 && i32(why) == 93)
	} else {
		testing.expect_value(t, string(names[:result.listed]), FIXTURE_PROVENANCE)
		testing.expect(t, result.value_size > 0 && result.value_size <= len(result.value))
	}
	testing.expect(t, result.id != {})
	return result
}

fixture_add_attribute :: proc(t: ^testing.T, fd: posix.FD, baseline: Raw_Metadata) -> bool {
	value: u8 = 1
	if !testing.expect_value(t, fixture_set_xattr(i32(fd), FIXTURE_ATTR, &value, 1, 0, 2), 0) do return false
	names: [128]u8
	n := fixture_list_xattrs(i32(fd), raw_data(names[:]), len(names), 0)
	extra :: FIXTURE_ATTR + "\x00"
	if testing.expect_value(t, n, baseline.listed + len(extra)) {
		actual := string(names[:n])
		if baseline.listed == 0 {
			testing.expect_value(t, actual, extra)
		} else {
			testing.expect(t, actual == FIXTURE_PROVENANCE + extra || actual == extra + FIXTURE_PROVENANCE)
			read: [4096]u8
			size := fixture_get_xattr(i32(fd), "com.apple.provenance", raw_data(read[:]), len(read), 0, 0)
			testing.expect_value(t, size, baseline.value_size)
			testing.expect(t, read == baseline.value, "Provenance changed while adding the fixture attribute")
		}
	}
	stored: u8
	testing.expect_value(t, fixture_get_xattr(i32(fd), FIXTURE_ATTR, &stored, 1, 0, 0), 1)
	testing.expect_value(t, stored, value)
	return true
}

fixture_created :: proc(user: rawptr, kind: local.Install_Creation, fd: posix.FD) {
	f := (^Fixture)(user)
	baseline := fixture_raw_metadata(f.t, fd)
	if len(f.created) > 0 {
		// A new inode may reuse the number of an already retired inode.
		if testing.expect(f.t, f.created_count < len(f.created)) {
			f.created[f.created_count] = baseline
			f.created_count += 1
		}
	}
	if !f.inject_creation || kind != f.inject_kind || f.injected != {} do return
	if f.inject_file {
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK || transmute(u16)st.st_mode & 0o170000 != 0o100000 do return
	}
	if fixture_add_attribute(f.t, fd, baseline) do f.injected = baseline.id
}

fixture_expect_created :: proc(f: ^Fixture, fd: posix.FD) {
	actual := fixture_raw_metadata(f.t, fd)
	#reverse for baseline in f.created[:f.created_count] {
		if baseline.id != actual.id do continue
		testing.expect(f.t, actual == baseline, "Installed metadata differs from its creation baseline")
		return
	}
	testing.expect(f.t, false, "No creation observation for an installed inode")
}

fixture_expect_published :: proc(f: ^Fixture, dst: posix.FD) {
	control := posix.openat(dst, ".delivery-control", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(f.t, control >= 0) do return
	defer testing.expect(f.t, posix.close(control) == .OK)
	fixture_expect_created(f, control)
	testing.expect_value(f.t, file_inode(control, ".pending"), 0)
	state := posix.openat(control, "state", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(f.t, state >= 0) do return
	defer testing.expect(f.t, posix.close(state) == .OK)
	fixture_expect_created(f, state)
}

fixture_expect_tree :: proc(f: ^Fixture, parent: posix.FD, name: cstring) {
	app := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(f.t, app >= 0) do return
	defer testing.expect(f.t, posix.close(app) == .OK)
	fixture_expect_created(f, app)
	members := [8]cstring{"Contents", "Contents/Info.plist", "Contents/MacOS",
		"Contents/MacOS/noko", "Contents/MacOS/noko-app", "Contents/MacOS/noko-storage",
		"Contents/Resources", "Contents/Resources/NokoAppIcon.icns"}
	for member in members {
		fd := posix.openat(app, member, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if !testing.expect(f.t, fd >= 0) do return
		fixture_expect_created(f, fd)
		testing.expect(f.t, posix.close(fd) == .OK)
	}
}

// The counted entry runs these on separate, disposable install roots, so an
// uncertain object can remain untouched until the fixture owner tears down.
native_metadata_refusals :: proc(t: ^testing.T, run, wsfd: posix.FD, ws: ^local.Workspace, outer: ^Fixture) {
	lanes := [4]struct{root, retained: cstring, kind: local.Install_Creation, mode: u16}{
		{"reject control", ".delivery-control", .Control, 0o700},
		{"reject pending", ".delivery-control/.pending", .Pending, 0o600},
		{"reject candidate", ".delivery-candidate", .Candidate, 0o700},
		{"reject member", ".delivery-candidate/Contents/Info.plist", .Member, 0o600},
	}
	for lane in lanes {
		dst := directory(run, lane.root, 0o700)
		if !testing.expect(t, dst >= 0) do return
		defer testing.expect(t, posix.close(dst) == .OK)
		f := Fixture{t = t, watch_fd = dst, compatible = true, inject_creation = true,
			inject_kind = lane.kind, inject_file = lane.kind == .Member}
		root := fixture_root(t, dst, ws, &f)
		defer testing.expect_value(t, local.root_close(&root), .None)
		empty := dd.State{root = id(dst)}
		request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
		grant := request_grant(t, &root, ws, &request, 30)
		out := local.apply(&root, ws, request, &grant)
		testing.expect_value(t, out.primary, .Identity)
		testing.expect_value(t, out.cleanup, .None)
		testing.expect_value(t, out.publication, .Recovery_Required)
		testing.expect_value(t, out.transaction, grant.transaction)
		testing.expect_value(t, out.state, empty)
		testing.expect(t, f.seen[30] && !f.leased && f.injected != {})
		testing.expect_value(t, file_inode(dst, lane.retained), f.injected.inode)
		testing.expect_value(t, entry_mode(dst, lane.retained), lane.mode)
		testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
		testing.expect_value(t, file_inode(dst, ".delivery-previous"), 0)
		if lane.kind == .Control || lane.kind == .Pending {
			testing.expect_value(t, file_inode(dst, ".delivery-control/state"), 0)
			testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
		} else {
			testing.expect(t, .Candidate in out.remaining)
			testing.expect(t, file_inode(dst, ".delivery-control/state") != 0)
			testing.expect_value(t, file_inode(dst, ".delivery-control/.pending"), 0)
			testing.expect_value(t, file_inode(dst, ".delivery-candidate/Contents/MacOS"), 0)
		}
		if lane.kind == .Pending || lane.kind == .Member {
			fd := posix.openat(dst, lane.retained, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if !testing.expect(t, fd >= 0) do return
			st: posix.stat_t
			testing.expect(t, posix.fstat(fd, &st) == .OK)
			testing.expect_value(t, st.st_size, posix.off_t(0))
			testing.expect(t, posix.close(fd) == .OK)
		}
		testing.expect_value(t, local.root_close(&root), .None)
		root = fixture_root(t, dst, ws, &f)
		reopened := local.apply(&root, ws, {verb = .Status}, nil)
		expected := dd.Error.Identity
		if lane.kind == .Pending do expected = .Recovery_Required
		testing.expect_value(t, reopened.primary, expected)
		testing.expect_value(t, reopened.publication, .Recovery_Required)
		testing.expect(t, !f.leased)
		testing.expect_value(t, file_inode(dst, lane.retained), f.injected.inode)
	}
	native_refuse_replacement_source(t, run, wsfd, ws, outer)
	native_record_versions(t, run, ws)
	native_refuse_existing_metadata(t, run, ws)
}

native_refuse_replacement_source :: proc(t: ^testing.T, run, wsfd: posix.FD, ws: ^local.Workspace, outer: ^Fixture) {
	dst := directory(run, "reject source identity", 0o700)
	if !testing.expect(t, dst >= 0) do return
	defer testing.expect(t, posix.close(dst) == .OK)
	f := Fixture{t = t, watch_fd = dst, compatible = true}
	root := fixture_root(t, dst, ws, &f)
	defer testing.expect_value(t, local.root_close(&root), .None)
	empty := dd.State{root = id(dst)}
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	grant := request_grant(t, &root, ws, &request, 31)
	// Put an independently created tree with identical bytes at the
	// original name. It has no creation evidence for these node identities.
	replacement: [dd.BUNDLE_MEMBER_COUNT+1]Raw_Metadata
	fixture_stage(t, ws, wsfd, PIN_A, "replacement", &replacement, false)
	if !testing.expect(t, posix.renameat(wsfd, "gen a", wsfd, "held gen a") == .OK) do return
	defer testing.expect(t, posix.renameat(wsfd, "held gen a", wsfd, "gen a") == .OK)
	if !testing.expect(t, posix.renameat(wsfd, "replacement", wsfd, "gen a") == .OK) do return
	defer testing.expect(t, posix.renameat(wsfd, "gen a", wsfd, "replacement") == .OK)
	out := local.apply(&root, ws, request, &grant)
	testing.expect_value(t, out.primary, .Identity)
	testing.expect_value(t, out.publication, .Recovery_Required)
	testing.expect_value(t, out.transaction, grant.transaction)
	testing.expect_value(t, out.state, empty)
	testing.expect(t, f.seen[31] && !f.leased)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
	testing.expect(t, replacement[0].id != outer.staged[0][0].id)
	testing.expect_value(t, file_inode(wsfd, "gen a/Noko.app"), replacement[0].id.inode)

	unbound, opened := local.workspace_open(wsfd, id(wsfd))
	if !testing.expect_value(t, opened, .None) do return
	defer testing.expect_value(t, local.workspace_close(&unbound), .None)
	legacy_dst := directory(run, "source without evidence", 0o700)
	if !testing.expect(t, legacy_dst >= 0) do return
	defer testing.expect(t, posix.close(legacy_dst) == .OK)
	legacy := fixture_root(t, legacy_dst, &unbound, &f)
	defer testing.expect_value(t, local.root_close(&legacy), .None)
	request = {verb = .Install, expect = {root = id(legacy_dst)}, bundle = PIN_A}
	grant = request_grant(t, &legacy, &unbound, &request, 36)
	out = local.apply(&legacy, &unbound, request, &grant)
	all_empty := true
	for member in replacement do all_empty = all_empty && member.listed == 0
	if all_empty {
		testing.expect_value(t, out.primary, .None)
		testing.expect_value(t, out.publication, .Committed)
		testing.expect(t, file_inode(legacy_dst, "Noko.app") != 0)
	} else {
		testing.expect_value(t, out.primary, .Identity)
		testing.expect_value(t, out.publication, .Recovery_Required)
		testing.expect_value(t, file_inode(legacy_dst, ".delivery-candidate"), 0)
		testing.expect_value(t, file_inode(legacy_dst, "Noko.app"), 0)
	}
	testing.expect(t, f.seen[36] && !f.leased)
}

native_refuse_existing_metadata :: proc(t: ^testing.T, run: posix.FD, ws: ^local.Workspace) {
	dst := directory(run, "reject existing metadata", 0o700)
	if !testing.expect(t, dst >= 0) do return
	defer testing.expect(t, posix.close(dst) == .OK)
	f := Fixture{t = t, watch_fd = dst, compatible = true}
	root := fixture_root(t, dst, ws, &f)
	defer testing.expect_value(t, local.root_close(&root), .None)
	request := dd.Request{verb = .Install, expect = {root = id(dst)}, bundle = PIN_A}
	grant := request_grant(t, &root, ws, &request, 32)
	installed := local.apply(&root, ws, request, &grant)
	if !testing.expect_value(t, installed.primary, .None) do return
	remove := dd.Request{verb = .Uninstall, expect = installed.state}
	grant = request_grant(t, &root, ws, &remove, 33)
	state := file_inode(dst, ".delivery-control/state")
	current := file_inode(dst, "Noko.app")
	for path in ([2]cstring{".delivery-control/state", "Noko.app/Contents/Info.plist"}) {
		fd := posix.openat(dst, path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if !testing.expect(t, fd >= 0) do return
		defer testing.expect(t, posix.close(fd) == .OK)
		baseline := fixture_raw_metadata(t, fd)
		if !fixture_add_attribute(t, fd, baseline) do return
		out := local.apply(&root, ws, remove, &grant)
		testing.expect_value(t, out.primary, .Identity)
		testing.expect_value(t, out.publication, .Recovery_Required)
		testing.expect_value(t, out.cleanup, .None)
		testing.expect(t, !f.seen[33] && !f.leased)
		testing.expect_value(t, file_inode(dst, path), baseline.id.inode)
		testing.expect_value(t, file_inode(dst, ".delivery-control/state"), state)
		testing.expect_value(t, file_inode(dst, "Noko.app"), current)
		testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), 0)
		testing.expect_value(t, fixture_remove_xattr(i32(fd), FIXTURE_ATTR, 0), 0)
		testing.expect(t, fixture_raw_metadata(t, fd) == baseline, "Fixture attribute removal failed to restore baseline")
		status := local.apply(&root, ws, {verb = .Status}, nil)
		testing.expect_value(t, status.primary, .None)
		testing.expect_value(t, status.state, installed.state)
	}
	// Change one byte on the same state inode from an inspector callback.
	// Apply already loaded and decoded the old bytes when the callback runs.
	f.alter_state = true
	out := local.apply(&root, ws, remove, &grant)
	f.alter_state = false
	testing.expect_value(t, out.primary, .Identity)
	testing.expect_value(t, out.state, installed.state)
	testing.expect_value(t, out.publication, .Recovery_Required)
	testing.expect(t, f.state_altered && !f.seen[33] && !f.leased)
	state_fd := posix.openat(dst, ".delivery-control/state", {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, state_fd >= 0) do return
	defer testing.expect(t, posix.close(state_fd) == .OK)
	actual: u8
	testing.expect_value(t, posix.pread(state_fd, &actual, 1, STATE_CUSTODY_OFFSET), 1)
	testing.expect_value(t, actual, f.old_state_byte ~ 1)
	testing.expect_value(t, id(state_fd).inode, state)
	testing.expect_value(t, file_inode(dst, "Noko.app"), current)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), 0)
	testing.expect_value(t, posix.pwrite(state_fd, &f.old_state_byte, 1, STATE_CUSTODY_OFFSET), 1)

}

V3_RECORD_SIZE :: 3408
V2_RECORD_SIZE :: 2435
STATE_HEADER :: 18
STATE_CHECKSUM :: 32
STATE_CAP :: 4096

fixture_seal_wire :: proc(bytes: []u8) {
	end := len(bytes) - STATE_CHECKSUM
	length := u32(end - STATE_HEADER)
	for i in 0..<4 do bytes[STATE_HEADER-1-i] = u8(length >> uint(8*i))
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes[:end])
	sha2.final(&hash, bytes[end:])
}

fixture_replace_wire :: proc(t: ^testing.T, fd: posix.FD, bytes: []u8) -> bool {
	return testing.expect(t, posix.pwrite(fd, raw_data(bytes), uint(len(bytes)), 0) == len(bytes) &&
		posix.ftruncate(fd, posix.off_t(len(bytes))) == .OK && posix.fsync(fd) == .OK)
}

native_record_versions :: proc(t: ^testing.T, run: posix.FD, ws: ^local.Workspace) {
	dst := directory(run, "record versions", 0o700)
	if !testing.expect(t, dst >= 0) do return
	defer testing.expect(t, posix.close(dst) == .OK)
	f := Fixture{t = t, watch_fd = dst}
	root := fixture_root(t, dst, ws, &f)
	defer testing.expect_value(t, local.root_close(&root), .None)
	request := dd.Request{verb = .Install, expect = {root = id(dst)}, bundle = PIN_A}
	grant := request_grant(t, &root, ws, &request, 34)
	installed := local.apply(&root, ws, request, &grant)
	if !testing.expect_value(t, installed.primary, .None) do return
	remove := dd.Request{verb = .Uninstall, expect = installed.state}
	grant = request_grant(t, &root, ws, &remove, 35)
	removed := local.apply(&root, ws, remove, &grant)
	if !testing.expect_value(t, removed.primary, .None) do return

	control := posix.openat(dst, ".delivery-control", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, control >= 0) do return
	defer testing.expect(t, posix.close(control) == .OK)
	state := posix.openat(control, "state", {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, state >= 0) do return
	defer testing.expect(t, posix.close(state) == .OK)
	original: [V3_RECORD_SIZE]u8
	if !testing.expect(t, posix.pread(state, raw_data(original[:]), len(original), 0) == len(original)) do return
	testing.expect_value(t, original[13], u8(3))
	control_baseline := fixture_raw_metadata(t, control)
	state_baseline := fixture_raw_metadata(t, state)
	status_request := dd.Request{verb = .Status}
	bad: [V3_RECORD_SIZE+1]u8
	copy(bad[:], original[:])
	self_stamp_tag :: V2_RECORD_SIZE-STATE_CHECKSUM+16+33
	bad[self_stamp_tag] = 0
	fixture_seal_wire(bad[:V3_RECORD_SIZE])
	if !fixture_replace_wire(t, state, bad[:V3_RECORD_SIZE]) do return
	testing.expect_value(t, local.apply(&root, ws, status_request, nil).primary, .Record)
	copy(bad[:], original[:])
	bad[V3_RECORD_SIZE-STATE_CHECKSUM] = 0
	fixture_seal_wire(bad[:])
	if !fixture_replace_wire(t, state, bad[:]) do return
	testing.expect_value(t, local.apply(&root, ws, status_request, nil).primary, .Record)

	for version in ([2]u8{1, 2}) {
		legacy: [STATE_CAP]u8
		end := V2_RECORD_SIZE - STATE_CHECKSUM
		legacy_end := end
		if version == 2 {
			copy(legacy[:], original[:end])
		} else {
			// v1 used a second, empty journal here. v2 replaced it with
			// the prior transaction and review fields of its first journal.
			prior :: STATE_HEADER + 16 + 120 + 96 + 128 + 363
			after_preparing :: prior + 363
			copy(legacy[:prior], original[:prior])
			copied := copy(legacy[after_preparing:], original[prior+48:end])
			legacy_end = after_preparing + copied
		}
		legacy[13] = version
		wire := legacy[:legacy_end+STATE_CHECKSUM]
		fixture_seal_wire(wire)
		if !fixture_replace_wire(t, state, wire) do return
		testing.expect_value(t, local.root_close(&root), .None)
		root = fixture_root(t, dst, ws, &f)
		status := local.apply(&root, ws, status_request, nil)
		if state_baseline.listed == 0 && control_baseline.listed == 0 {
			testing.expect_value(t, status.primary, .None)
			testing.expect_value(t, status.state, removed.state)
		} else {
			testing.expect_value(t, status.primary, .Identity)
			testing.expect_value(t, status.publication, .Recovery_Required)
		}
		unchanged: [STATE_CAP]u8
		n := posix.pread(state, raw_data(unchanged[:]), len(unchanged), 0)
		if testing.expect(t, n == len(wire)) do testing.expect(t, string(unchanged[:int(n)]) == string(wire))
		testing.expect_value(t, file_inode(control, "state"), state_baseline.id.inode)
		testing.expect_value(t, file_inode(control, ".pending"), 0)
	}
	if !fixture_replace_wire(t, state, original[:]) do return
	status := local.apply(&root, ws, status_request, nil)
	testing.expect_value(t, status.primary, .None)
	testing.expect_value(t, status.state, removed.state)
	testing.expect(t, fixture_raw_metadata(t, state) == state_baseline)
	testing.expect(t, fixture_raw_metadata(t, control) == control_baseline)
	// A complete copy of the valid file cannot inherit its self ID.
	replacement := posix.openat(dst, "state substitute", {.RDWR, .EXCL, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode(0o600))
	if !testing.expect(t, replacement >= 0) do return
	defer testing.expect(t, posix.close(replacement) == .OK)
	if !fixture_replace_wire(t, replacement, original[:]) do return
	if !testing.expect(t, posix.renameat(control, "state", dst, "held state") == .OK) do return
	defer testing.expect(t, posix.renameat(dst, "held state", control, "state") == .OK)
	if !testing.expect(t, posix.renameat(dst, "state substitute", control, "state") == .OK) do return
	defer testing.expect(t, posix.renameat(control, "state", dst, "state substitute") == .OK)
	rejected := local.apply(&root, ws, status_request, nil)
	testing.expect_value(t, rejected.primary, .Identity)
	testing.expect_value(t, rejected.publication, .Recovery_Required)
	testing.expect_value(t, file_inode(control, "state"), id(replacement).inode)
	testing.expect_value(t, file_inode(dst, "held state"), state_baseline.id.inode)
	testing.expect_value(t, file_inode(control, ".pending"), 0)

}
