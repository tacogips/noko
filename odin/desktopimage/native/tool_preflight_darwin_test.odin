#+test

#+build darwin
package imagenative

import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

foreign import preflight_test_libc "system:c"
foreign preflight_test_libc {
	@(link_name = "fgetxattr")
	preflight_test_get_xattr :: proc "c" (fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> int ---
}

Preflight_Test_Host :: struct {
	calls: int,
	no_restriction: bool,
}

preflight_test_current :: proc(data: rawptr, check: Tool_Host_Check) -> (Tool_Host_Facts, Engine_Outcome) {
	host := (^Preflight_Test_Host)(data)
	host.calls += 1
	return {
		checked = check, grant = check.boundary.grant, now = tool_preflight_clock(4),
		consumed = true, custody = true, immutable_names = true, native_identity = true,
		effects_enforced = !host.no_restriction,
	}, {.Complete, .None, .None}
}

@(test)
native_tool_preflight_rejects_before_any_tool_start :: proc(t: ^testing.T) {
	Fault :: enum {
		Bad_Install, Wrong_Install_Root, Expired, No_Restriction, Wrong_Policy,
		Sibling_Prefix, Wrong_Digest, Wrong_Case, Alias, FIFO,
	}
	for fault in Fault {
		f: Preflight_Test_Files
		ready := preflight_test_files_init(t, &f)
		defer preflight_test_files_destroy(t, &f)
		if !ready do return
		input, b, r := preflight_test_inputs(&f)
		p: Tool_Preparation
		host: Preflight_Test_Host
		input.host = {&host, preflight_test_current}
		// Independent synthetic controls deliberately deny installation.
		// The production API never starts a process and no real tool is opened.
		primary := dd.Error.Pin
		calls := 1
		// The four pins match the synthetic stapler path's component count.
		// The zero slash pin yields Identity before any installation leaf opens.
		install_edges: [4]dd.Root_ID
		if fault == .Wrong_Install_Root || fault == .Wrong_Digest {
			input.installation = {edges = install_edges[:], developer_root = {1, 1}, max_length = 4}
		}
		switch fault {
		case .Bad_Install:
		case .Wrong_Install_Root:
			primary = .Identity
		case .Expired:
			f.engine.grant.deadline = 1
			b.grant = f.engine.grant
			primary, calls = .Timeout, 0
		case .No_Restriction:
			host.no_restriction = true
			primary = .Authority
		case .Wrong_Policy:
			f.policy.signing.selector = "Different synthetic identity"
			calls = 0
		case .Sibling_Prefix:
			r.paths.dmg = "/offline parent/candidate-01000000000000000000000000000000-decoy/" + PREFLIGHT_TEST_DMG
			primary = .Identity
		case .Wrong_Digest:
			f.pins.nodes[.DMG].file.content.digest[0] ~= 1
		case .Wrong_Case:
			d := f.fd[.Set]
			if !testing.expect_value(t, posix.renameat(d, PREFLIGHT_TEST_DMG, d, "old.dmg"), posix.result.OK) ||
			   !testing.expect_value(t, posix.renameat(d, "old.dmg", d, "Noko-app-1.2.3-darwin-arm64.dmg"), posix.result.OK) {
				return
			}
			primary = .Identity
		case .Alias, .FIFO:
			d := f.fd[.Set]
			if !testing.expect_value(t, posix.unlinkat(d, PREFLIGHT_TEST_DMG, {}), posix.result.OK) do return
			if fault == .Alias {
				if !testing.expect_value(t, posix.symlinkat(PREFLIGHT_TEST_DMG + ".sha256", d, PREFLIGHT_TEST_DMG), posix.result.OK) {
					return
				}
			} else {
				if !testing.expect_value(t, posix.mkfifoat(d, PREFLIGHT_TEST_DMG, transmute(posix.mode_t)u16(0o600)), posix.result.OK) {
					return
				}
			}
			primary = .Identity
		}
		if fault == .Wrong_Case || fault == .Alias || fault == .FIFO {
			// Keep the independent file pin. Advance only the fixture parent
			// stamp so the named-edge guard sees the attempted substitution.
			stamp, status := held_file_stat(f.fd[.Set])
			if !testing.expect_value(t, status, .None) do return
			f.pins.nodes[.Set].stat = stamp
			device_is_case_sensitive := false
			if fault == .Wrong_Case {
				st: posix.stat_t
				device_is_case_sensitive = posix.fstatat(f.fd[.Set], PREFLIGHT_TEST_DMG, &st, {.SYMLINK_NOFOLLOW}) != .OK
			}
			if device_is_case_sensitive do primary = .Membership
		}
		pre, result := prepare_native_tool(&p, input, b, r)
		testing.expect_value(t, pre, Tool_Preflight{})
		testing.expectf(t, result == (Engine_Outcome{.Refused, primary, .None}),
			"%v preflight returned %v, expected refusal %v", fault, result, primary)
		testing.expect_value(t, host.calls, calls)
		_, executable, cwd := native_prepared_tool(&p)
		testing.expect_value(t, executable, posix.FD(-1))
		testing.expect_value(t, cwd, posix.FD(-1))
		testing.expect_value(t, destroy_tool_preparation(&p), .None)
	}
}

@(test)
native_tool_preflight_binds_original_creation_and_proves_absence :: proc(t: ^testing.T) {
	Control :: enum {
		Witnessed, Missing_Parent_Pin, Wrong_Parent_Slot, Wrong_Parent_Request, Wrong_Parent_Stamp,
		Parent_Absence, Missing_Set_Pin, Missing_Checksum_Pin, Missing_Manifest_Pin, DMG_Absence,
	}
	for control in Control {
		f: Preflight_Test_Files
		ready := preflight_test_files_init(t, &f)
		defer preflight_test_files_destroy(t, &f)
		if !ready do return
		// Query the live fixture independently of the observer and its pins.
		// ENOATTR is the only valid absent result. No OS metadata is modified.
		provenance: [Tool_Operand_Slot]int
		for slot in ([2]Tool_Operand_Slot{.Parent, .DMG}) {
			n := preflight_test_get_xattr(i32(f.fd[slot]), "com.apple.provenance", nil, 0, 0, 0)
			err := posix.errno()
			absent := n == -1 && err == posix.Errno(93)
			if !testing.expectf(t, absent || (0 < n && n <= 4096),
				"%v provenance probe returned length %v and errno %v", slot, n, err) {
				return
			}
			if !testing.expectf(t, absent == (f.pins.nodes[slot].creation.stamp == HELD_METADATA_ABSENT),
				"%v creation evidence disagrees with the provenance probe (length %v)", slot, n) {
				return
			}
			provenance[slot] = n
		}
		input, b, r := preflight_test_inputs(&f)
		host: Preflight_Test_Host
		input.host = {&host, preflight_test_current}
		// This fails specifically at the installation slash pin, after
		// successful operand admission. No installed tools are needed.
		install_edges: [4]dd.Root_ID
		input.installation = {edges = install_edges[:], developer_root = {1, 1}, max_length = 4}
		slot := Tool_Operand_Slot.Parent
		want := dd.Error.Pin
		switch control {
		case .Witnessed:
			want = .Identity
		case .Missing_Parent_Pin:
			f.pins.nodes[.Parent].creation = {}
		case .Wrong_Parent_Slot:
			f.pins.parent_creation_scope.slot = "wrong-release"
		case .Wrong_Parent_Request:
			f.pins.parent_creation_scope.request = b.grant.request
		case .Wrong_Parent_Stamp:
			stamp := &f.pins.nodes[.Parent].creation.stamp
			stamp^ = {tag = 2, digest = {0 = 1}} if stamp^ == HELD_METADATA_ABSENT else HELD_METADATA_ABSENT
			want = .Metadata
		case .Parent_Absence, .DMG_Absence:
			if control == .Parent_Absence {
				f.pins.parent_creation_scope = {}
			} else {
				slot = .DMG
			}
			f.pins.nodes[slot].creation = {}
			want = .Metadata if provenance[slot] > 0 else .Identity
		case .Missing_Set_Pin:
			slot = .Set
			f.pins.nodes[slot].creation = {}
		case .Missing_Checksum_Pin:
			slot = .Checksum
			f.pins.nodes[slot].creation = {}
		case .Missing_Manifest_Pin:
			slot = .Manifest
			f.pins.nodes[slot].creation = {}
		}
		p: Tool_Preparation
		defer testing.expect_value(t, destroy_tool_preparation(&p), .None)
		pre, outcome := prepare_native_tool(&p, input, b, r)
		testing.expect_value(t, pre, Tool_Preflight{})
		testing.expectf(t, outcome == (Engine_Outcome{.Refused, want, .None}),
			"%v preflight control at %v returned %v, expected refusal %v (parent provenance length %v, DMG length %v)",
			control, slot, outcome, want, provenance[.Parent], provenance[.DMG])
		testing.expect_value(t, host.calls, 1)
		_, executable, cwd := native_prepared_tool(&p)
		testing.expect_value(t, executable, posix.FD(-1))
		testing.expect_value(t, cwd, posix.FD(-1))
	}
}

@(test)
native_tool_preflight_refuses_unexpected_work_output_with_current_parent_stamp :: proc(t: ^testing.T) {
	f: Preflight_Test_Files
	ready := preflight_test_files_init(t, &f)
	defer preflight_test_files_destroy(t, &f)
	if !ready do return
	work := f.fd[.Work]
	fd := posix.openat(work, "archive.zip", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) do return
	if !testing.expect_value(t, posix.close(fd), posix.result.OK) do return
	stamp, status := held_file_stat(work)
	if !testing.expect_value(t, status, .None) do return
	// Advance only the fixture's supplied directory revision. Its original
	// creation evidence and the expected absence of the archive still apply.
	f.pins.nodes[.Work].stat = stamp
	input, b, r := preflight_test_inputs(&f)
	host: Preflight_Test_Host
	input.host = {&host, preflight_test_current}
	p: Tool_Preparation
	defer testing.expect_value(t, destroy_tool_preparation(&p), .None)
	pre, outcome := prepare_native_tool(&p, input, b, r)
	testing.expect_value(t, pre, Tool_Preflight{})
	testing.expect_value(t, outcome, Engine_Outcome{.Refused, .Membership, .None})
	testing.expect_value(t, host.calls, 1)
	_, executable, cwd := native_prepared_tool(&p)
	testing.expect_value(t, executable, posix.FD(-1))
	testing.expect_value(t, cwd, posix.FD(-1))
}

@(test)
native_tool_preflight_fixed_path_classes :: proc(t: ^testing.T) {
	p, err := approval_decode(Approval_Policy, transmute([]u8)string(approval_vector_policy))
	if !testing.expect_value(t, err, .None) do return
	r, request_err := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	if !testing.expect_value(t, request_err, .None) do return
	tools := Tool_Policy{
		signing = {r.policy, p.keychain, p.keychain_id, p.selector, p.profile, p.team, p.leaf},
		identity_ref = p.identity_ref, profile_ref = p.profile_ref, storage_id = p.identifiers[.Storage],
		cli_id = p.identifiers[.CLI], developer_root = p.developer_root, tools = p.tools, timeout = p.timeouts,
	}
	a := Tool_Authority{r.attempt, .Production, r.policy, {0 = 44}, r.stage.version, r.signing_text, r.produce_network, 99}
	testing.expect_value(t, validate_tool_policy(&tools, a), .None)
	controls := [?]struct{tag: Apple_Tool, fixed, decoy: string}{
		{.Codesign, "/usr/bin/codesign", "/usr/local/bin/codesign"},
		{.Ditto, "/usr/bin/ditto", "/usr/Bin/ditto"},
		{.Spctl, "/usr/sbin/spctl", "/usr/bin/spctl"},
		{.Hdiutil, "/usr/bin/hdiutil", "/usr/bin/./hdiutil"},
		{.Notarytool, "/developer/bin/notarytool", "/developer-sibling/bin/notarytool"},
		{.Stapler, "/developer/bin/stapler", "/developer/bin/Stapler"},
	}
	for row in controls {
		testing.expect_value(t, tools.tools[row.tag].path, row.fixed)
		bad := tools
		bad.tools[row.tag].path = row.decoy
		testing.expect_value(t, validate_tool_policy(&bad, a), .Policy)
		bad = tools
		bad.tools[row.tag].digest = {}
		testing.expect_value(t, validate_tool_policy(&bad, a), .Policy)
	}
}

@(test)
native_tool_pin_streams_fresh_data_fork_and_rejects_drift :: proc(t: ^testing.T) {
	f: Preflight_Test_Files
	ready := preflight_test_files_init(t, &f)
	defer preflight_test_files_destroy(t, &f)
	if !ready do return
	fd := f.fd[.DMG]
	// Inert bytes with Mach-O magic and an independent digest.
	bytes := [7]u8{0xcf, 0xfa, 0xed, 0xfe, 0x53, 0x4f, 0x4c}
	digest := dd.Digest{0x29, 0x10, 0x7e, 0x0a, 0x09, 0xf0, 0x96, 0x2a, 0xe0, 0xe4, 0xf6, 0x31, 0x0d, 0xfe, 0xf8, 0x09, 0xaa, 0xaf, 0x65, 0x9f, 0xd8, 0x2d, 0xce, 0x54, 0xa3, 0xe8, 0x07, 0xea, 0x99, 0xfd, 0x66, 0x35}
	testing.expect_value(t, posix.pwrite(fd, raw_data(bytes[:]), 7, 0), 7)
	stamp, status := held_file_stat(fd)
	testing.expect_value(t, status, .None)
	content, measured := tool_measure_data_fork(fd, stamp, 7, digest)
	testing.expect_value(t, measured, engine_ok())
	testing.expect_value(t, content, Held_File_Content{7, digest})
	_, wrong := tool_measure_data_fork(fd, stamp, 7, PREFLIGHT_TEST_DIGEST)
	testing.expect_value(t, wrong.primary, .Pin)
	_, short := tool_measure_data_fork(fd, stamp, 6, digest)
	testing.expect_value(t, short.primary, .Bounds)
	bytes[0] = '#'
	testing.expect_value(t, posix.pwrite(fd, raw_data(bytes[:]), 7, 0), 7)
	_, stale := tool_measure_data_fork(fd, stamp, 7, digest)
	testing.expect(t, engine_bad(stale))
	now, checked := held_file_stat(fd)
	testing.expect_value(t, checked, .None)
	_, format := tool_measure_data_fork(fd, now, 7, digest)
	testing.expect_value(t, format.primary, .Image)
}

@(test)
native_tool_preflight_matches_engine_boundaries :: proc(t: ^testing.T) {
	calls := [?]struct{boundary: Engine_Boundary, intent: Tool_Intent}{
		{{{operation = .Produce}, .Verify_Storage}, {.Verify_Signature, .Storage, false}},
		{{{operation = .Produce}, .App_Recheck}, {.Verify_Signature, .App, false}},
		{{{operation = .Produce}, .Dmg_Accept}, {.Submit, .DMG, false}},
		{{{operation = .Verify}, .Candidate_Image}, {.Validate_Ticket, .DMG, false}},
		{{{operation = .Verify}, .Candidate_Image}, {.Verify_Signature, .DMG, false}},
		{{{operation = .Verify}, .Candidate_Image}, {.Assess, .DMG, false}},
		{{{operation = .Verify}, .Candidate_Image}, {.Verify_Image, .DMG, false}},
		{{{operation = .Handoff}, .Copy_Image}, {.Verify_Image, .DMG, false}},
		{{{operation = .Produce}, .Observe_Production}, {.Verify_Signature, .CLI, true}},
		{{{operation = .Verify}, .Observe_Candidate}, {.Validate_Ticket, .App, true}},
		{{{operation = .Handoff}, .Observe_Copy}, {.Assess, .App, true}},
		{{{operation = .Handoff}, .Detach_Copy}, {.Detach, .DMG, false}},
	}
	for call in calls {
		testing.expect(t, tool_boundary_matches(call.boundary, call.intent))
		wrong := call.intent
		wrong.mounted = !wrong.mounted
		testing.expect(t, !tool_boundary_matches(call.boundary, wrong))
		boundary := call.boundary
		boundary.grant.operation = .Invalid
		testing.expect(t, !tool_boundary_matches(boundary, call.intent))
	}
}
