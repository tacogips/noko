#+test

package imagenative

import "core:testing"

@(private)
Tool_Mount_Test :: struct {
	f: Fixture,
	inv: Tool_Invocation,
	associations: [2]Mount_Observation,
	devices: [4]Tool_Mount_Device,
	before, after: Tool_Mount_Frame,
}

// Initialize in place so the frame slices keep borrowing the fixture arrays.
@(private)
tool_mount_test_init :: proc(t: ^testing.T, test: ^Tool_Mount_Test, scope := Tool_Scope.Production) -> bool {
	test.f = fixture()
	test.f.authority.scope = scope
	f := &test.f
	pre := fixture_preflight(f, .Hdiutil, 1, f.dmg)
	inv, err := build_tool(&f.policy, f.authority, f.paths, {.Attach, .DMG, false}, pre)
	if !testing.expect_value(t, err, Tool_Error.None) do return false
	test.inv = inv
	test.associations = {
		f.mount,
		{
			image = {"/foreign/other.dmg", {81, 2}, {0 = 5}},
			mountpoint = "/foreign/mount", mountpoint_id = {81, 20},
			device = "/dev/disk98", device_id = {10, 98},
			volume_device = "/dev/disk98s2", volume_device_id = {10, 99},
			mounted_root = {91, 2}, mounted = true, read_only = true, unique_filesystem = true,
		},
	}
	test.devices = {
		{f.mount.device, f.mount.device_id, .Whole},
		{f.mount.volume_device, f.mount.volume_device_id, .Filesystem},
		{"/dev/disk77s1", {10, 7}, .Metadata},
		{"/dev/disk98", {10, 98}, .Whole},
	}
	test.before = {
		authority = f.authority, call = inv.id, sample = 10, coverage = .Complete, exclusive = true,
		image = f.dmg, directory = {f.mount.mountpoint, f.mount.mountpoint_id, .Private_Empty_Visible},
		associations = test.associations[1:], devices = test.devices[3:],
	}
	test.after = test.before
	test.after.sample = 11
	test.after.directory.state = .Private_Empty_Held
	test.after.associations = test.associations[:]
	test.after.devices = test.devices[:]
	return true
}

@(test)
native_mount_attach_independent_frames :: proc(t: ^testing.T) {
	for scope in ([3]Tool_Scope{.Production, .Candidate, .Copy}) {
		test: Tool_Mount_Test
		if !tool_mount_test_init(t, &test, scope) do return
		inv := &test.inv
		e := fixture_exec(&test.f, inv, FAKE_ATTACH_XML)
		testing.expect(t, tool_mount_before_attach(inv, test.before))
		r := tool_mount_after_attach(inv, e, test.before, test.after)
		testing.expect(t, r.execution_error == .None && r.evidence_error == .None && !r.recovery_required)
		testing.expect(t, r.ownership.attachment != {} && r.receipt.attachment == r.ownership.attachment)
		testing.expect_value(t, r.ownership.attachment.volume_device_id, test.f.mount.volume_device_id)
		testing.expect_value(t, r.ownership.attachment.mounted_root, test.f.mount.mounted_root)
		testing.expect_value(t, r.ownership.attachment.scope, scope)

		// Swapping enumeration order or adding an unrelated mounted image
		// between samples cannot turn it into an owned object.
		reordered := [2]Mount_Observation{test.associations[1], test.associations[0]}
		after := test.after
		after.associations = reordered[:]
		testing.expect_value(t, tool_mount_after_attach(inv, e, test.before, after), r)
		after.devices = test.devices[:3]
		testing.expect_value(t, tool_mount_after_attach(inv, e, test.before, after), r)
	}
}

@(test)
native_mount_attach_refuses_unknown_prior_and_ambiguous_facts :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	if !tool_mount_test_init(t, &test) do return
	inv := &test.inv
	e := fixture_exec(&test.f, inv, FAKE_ATTACH_XML)

	Fault :: enum {
		No_Baseline, Partial_After, Lost_Custody, Covered, Changed_ID, Old_Sample, Changed_Call, Grant,
		Changed_Image_ID, Changed_Image_Bytes, Foreign_Image, Other_Point, Other_Disk, Other_Partition,
		Root_Is_Directory, Writable, Multiple, Unmounted, Duplicate, Same_Image_Elsewhere,
		Same_Point_Other_Image, Missing_Whole, Missing_Volume, Volume_Alias, Prior_Association,
		Prior_Node, Prior_Partition, Prior_Node_ID, Unknown_Partition, Duplicate_Metadata,
	}
	for fault in Fault {
		before, after := test.before, test.after
		rows := test.associations
		devices := test.devices
		after.associations, after.devices = rows[:], devices[:]
		switch fault {
		case .No_Baseline: before = {}
		case .Partial_After: after.coverage = .Partial
		case .Lost_Custody: after.exclusive = false
		case .Covered: before.directory.state = .Private_Empty_Held
		case .Changed_ID: after.directory.id.inode += 1
		case .Old_Sample: after.sample = before.sample
		case .Changed_Call: after.call[0] += 1
		case .Grant: after.authority.network = {}
		case .Changed_Image_ID: rows[0].image.id.inode += 1
		case .Changed_Image_Bytes: rows[0].image.digest[0] += 1
		case .Foreign_Image: rows[0].image = rows[1].image
		case .Other_Point: rows[0].mountpoint = "/foreign/elsewhere"
		case .Other_Disk: rows[0].device = "/dev/disk78"
		case .Other_Partition: rows[0].volume_device = "/dev/disk77s3"
		case .Root_Is_Directory: rows[0].mounted_root = rows[0].mountpoint_id
		case .Writable: rows[0].read_only = false
		case .Multiple: rows[0].unique_filesystem = false
		case .Unmounted: rows[0].mounted = false
		case .Duplicate: rows[1] = rows[0]
		case .Same_Image_Elsewhere: rows[1].image = rows[0].image
		case .Same_Point_Other_Image: rows[1].mountpoint = rows[0].mountpoint
		case .Missing_Whole: after.devices = devices[1:]
		case .Missing_Volume: devices[1] = devices[3]
		case .Volume_Alias: devices[3] = {"/dev/disk99s2", devices[1].id, .Filesystem}
		case .Prior_Association:
			rows[1].volume_device = rows[0].volume_device
			before.associations = rows[1:]
			after.associations = rows[:1]
		case .Unknown_Partition: devices[2].kind = .Unknown
		case .Duplicate_Metadata: devices[3] = devices[2]
		case .Prior_Node: before.devices = devices[:1]
		case .Prior_Partition: before.devices = devices[2:3]
		case .Prior_Node_ID:
			devices[3] = {"/dev/disk99", rows[0].device_id, .Whole}
			before.devices, after.devices = devices[3:], devices[:3]
		}
		r := tool_mount_after_attach(inv, e, before, after)
		testing.expectf(t, r.ownership == (Tool_Mount_Ownership{}) && r.receipt == (Tool_Receipt{}) &&
			r.recovery_required && r.evidence_error != .None, "%v: %v", fault, r.evidence_error)
	}
}

@(test)
native_mount_attach_preserves_effect_and_errors_separately :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	if !tool_mount_test_init(t, &test) do return
	inv := &test.inv
	for expected in ([?]Tool_Error{.Authority, .Failed, .Malformed, .Bounds, .Identity, .Recovery_Required}) {
		e := fixture_exec(&test.f, inv, FAKE_ATTACH_XML)
		#partial switch expected {
		case .Authority: e.authority_current = false
		case .Failed: e.exit_code = 7
		case .Malformed: e.stdout = transmute([]u8)string("broken plist")
		case .Bounds: e.stdout_overflow = true
		case .Identity:
			e.stdout = transmute([]u8)string(FAKE_PLIST_HEAD + FAKE_DISK +
				"<dict><key>dev-entry</key><string>/dev/disk77s3</string>" +
				"<key>mount-point</key><string>/offline fixture/m &amp; n</string></dict>" + FAKE_PLIST_TAIL)
		case .Recovery_Required: e.cleanup_clean = false
		case:
		}
		r := tool_mount_after_attach(inv, e, test.before, test.after)
		testing.expect(t, r.receipt == {} && r.recovery_required && r.may_have_started && r.ownership.attachment != {})
		testing.expect_value(t, r.observed_attachment, r.ownership.attachment)
		if expected == .Malformed || expected == .Identity {
			testing.expect_value(t, r.execution_error, Tool_Error.None)
			testing.expect_value(t, r.evidence_error, expected)
		} else {
			testing.expect_value(t, r.execution_error, expected)
		}
	}
	e := fixture_exec(&test.f, inv, FAKE_ATTACH_XML)
	e.invocation[0] += 1
	r := tool_mount_after_attach(inv, e, test.before, test.after)
	testing.expect(t, r.may_have_started && r.recovery_required && r.ownership == {} && r.observed_attachment != {})
	e.invocation = inv.id
	e.state = .Not_Started
	r = tool_mount_after_attach(inv, e, test.before, test.after)
	testing.expect(t, !r.may_have_started && r.recovery_required && r.ownership == {} && r.observed_attachment != {})
}

@(private)
tool_mount_test_owned :: proc(t: ^testing.T, test: ^Tool_Mount_Test) -> (Tool_Mount_Ownership, bool) {
	if !tool_mount_test_init(t, test) do return {}, false
	r := tool_mount_after_attach(&test.inv, fixture_exec(&test.f, &test.inv, FAKE_ATTACH_XML), test.before, test.after)
	return r.ownership, testing.expect(t, r.receipt.attachment != {} && r.ownership.attachment == r.receipt.attachment)
}

@(test)
native_mount_mounted_operation_requires_both_current_samples :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	owned, initialized := tool_mount_test_owned(t, &test)
	if !initialized do return
	f := &test.f
	paths := f.paths
	paths.app = FIXTURE_MOUNT + "/Noko.app"
	for intent, i in ([?]Tool_Intent{
		{.Verify_Signature, .Storage, true}, {.Verify_Signature, .CLI, true},
		{.Verify_Signature, .Main, true}, {.Verify_Signature, .App, true},
		{.Validate_Ticket, .App, true}, {.Assess, .App, true},
	}) {
		pre := fixture_preflight(f, tool_for(intent), u8(i + 2))
		pre.attachment, pre.current_mount = owned.attachment, f.mount
		inv, err := build_tool(&f.policy, f.authority, paths, intent, pre)
		if !testing.expect_value(t, err, Tool_Error.None) do return
		before, after := test.after, test.after
		before.call, after.call = inv.id, inv.id
		before.sample, after.sample = 20, 21
		e := fixture_exec(f, &inv)
		r := tool_mount_after_mounted(&inv, owned, e, before, after)
		testing.expect(t, r.execution_error == .None && r.evidence_error == .None && r.receipt.intent == intent)
		e.state = .Unknown
		r = tool_mount_after_mounted(&inv, owned, e, before, after)
		testing.expect(t, r.execution_error == .Recovery_Required && r.recovery_required && r.receipt == {})
		e.state = .Exited

		Fault :: enum { Mounted_Once, Same_Sample, Missing_Pre, Drift, Wrong_Pre_Child, Wrong_Call, Wrong_Authority }
		for fault in Fault {
			early, late, execution := before, after, e
			rows := test.associations
			switch fault {
			case .Mounted_Once: late = {}
			case .Same_Sample: late = early
			case .Missing_Pre: early = {}
			case .Drift:
				rows[0].mounted_root.inode += 1
				late.associations = rows[:]
			case .Wrong_Pre_Child: execution.mount_before.image.id.inode += 1
			case .Wrong_Call: late.call = test.inv.id
			case .Wrong_Authority: late.authority.policy_digest[0] += 1
			}
			r = tool_mount_after_mounted(&inv, owned, execution, early, late)
			testing.expectf(t, r.evidence_error == .Identity && r.receipt == (Tool_Receipt{}) &&
				r.recovery_required, "%v %v", intent, fault)
		}
	}
}

@(test)
native_mount_ownership_compares_every_claim_field :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	owned, initialized := tool_mount_test_owned(t, &test)
	if !initialized do return
	current := test.after
	current.sample += 1
	_, matched := tool_mount_owned_current(owned, owned.attachment, current, current.call)
	testing.expect(t, matched)
	Fault :: enum {
		Attempt, Invocation, Request, Scope, Image_Path, Image_ID, Image_Digest, Mountpoint, Mountpoint_ID,
		Device, Device_ID, Partition, Partition_ID, Mounted_Root,
	}
	for fault in Fault {
		a := owned.attachment
		switch fault {
		case .Attempt: a.attempt[0] += 1
		case .Invocation: a.invocation[0] += 1
		case .Request: a.request_digest[0] += 1
		case .Scope: a.scope = .Candidate
		case .Image_Path: a.image.path = "/foreign/other.dmg"
		case .Image_ID: a.image.id.inode += 1
		case .Image_Digest: a.image.digest[0] += 1
		case .Mountpoint: a.mountpoint = "/foreign/other"
		case .Mountpoint_ID: a.mountpoint_id.inode += 1
		case .Device: a.device = "/dev/disk78"
		case .Device_ID: a.device_id.inode += 1
		case .Partition: a.volume_device = "/dev/disk77s3"
		case .Partition_ID: a.volume_device_id.inode += 1
		case .Mounted_Root: a.mounted_root.inode += 1
		}
		m, same := tool_mount_owned_current(owned, a, current, current.call)
		testing.expectf(t, !same && m == (Mount_Observation{}), "%v", fault)
	}
	_, matched = tool_mount_owned_current({}, owned.attachment, current, current.call)
	testing.expect(t, !matched)
	_, matched = tool_mount_owned_current(owned, owned.attachment, test.after, test.after.call)
	testing.expect(t, !matched)
}

@(test)
native_mount_detach_requires_verified_and_independent_disappearance :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	owned, initialized := tool_mount_test_owned(t, &test)
	if !initialized do return
	f := &test.f
	verified := Verified_Mount{owned.attachment, {0 = 12}}
	pre := fixture_preflight(f, .Hdiutil, 2)
	pre.verified_mount, pre.current_mount = verified, f.mount
	inv, err := build_tool(&f.policy, f.authority, f.paths, {.Detach, .DMG, false}, pre)
	if !testing.expect_value(t, err, Tool_Error.None) do return
	before, after := test.after, test.before
	before.call, after.call = inv.id, inv.id
	before.sample, after.sample = 30, 31
	e := fixture_exec(f, &inv)
	r := tool_mount_after_detach(&inv, owned, verified, verified, e, before, after, true)
	testing.expect(t, r.call == inv.id && r.may_have_started && !r.recovery_required, "Complete")
	testing.expect(t, r.execution_error == .None && r.evidence_error == .None, "Complete")
	testing.expect_value(t, r.receipt.detached, owned.attachment)
	complete := Detach_Observation{owned.attachment, f.mount.mountpoint_id, true, true}
	testing.expect_value(t, r.disappearance, complete)

	// The public interpreter requires each independent fact, even when the
	// other fact and every execution and identity check are satisfied.
	for unmounted in ([2]bool{false, true}) {
		partial := complete
		partial.unmounted, partial.device_detached = unmounted, !unmounted
		receipt, interpretation := interpret_tool_result(&inv, e, {detach = partial})
		testing.expectf(t, receipt == (Tool_Receipt{}) && interpretation == .Recovery_Required,
			"Unilateral observation: unmounted=%v device_detached=%v receipt=%v error=%v",
			partial.unmounted, partial.device_detached, receipt, interpretation)
	}

	Fault :: enum {
		No_Verification, Wrong_Verification, Readers, Wrong_Vector, Before_Changed, After_Unavailable,
		Wrong_Directory, Still_Mounted, Still_Associated, Replaced, Mountpoint_ID_Alias, Whole_Lingers,
		Volume_Lingers, Partition_Lingers, Node_Alias, Failed_Exit, Authority, Timeout, Cleanup, Not_Started,
		Unknown_With_No_Post, Wrong_Child_Call,
	}
	for fault in Fault {
		early, late, execution := before, after, e
		retained, supplied := verified, verified
		detach, closed := inv, true
		rows, devices := test.associations, test.devices
		switch fault {
		case .No_Verification: retained, supplied = {}, {}
		case .Wrong_Verification: supplied.inventory[0] += 1
		case .Readers: closed = false
		case .Wrong_Vector: detach.words[2] = "/dev/disk98"
		case .Before_Changed:
			rows[0].volume_device_id.inode += 1
			early.associations = rows[:]
		case .After_Unavailable: late.coverage = .Unavailable
		case .Wrong_Directory: late.directory.id.inode += 1
		case .Still_Mounted:
			late.directory.state = .Private_Empty_Held
			late.associations, late.devices = rows[:], devices[:]
		case .Still_Associated:
			// The image-to-device association lingers without a mountpoint
			// claim. Isolate it from lingering device-node evidence.
			rows[0] = {
				image = f.mount.image,
				device = f.mount.device, device_id = f.mount.device_id,
				volume_device = f.mount.volume_device, volume_device_id = f.mount.volume_device_id,
			}
			late.associations = rows[:]
		case .Replaced:
			rows[1].mountpoint = f.mount.mountpoint
			late.associations = rows[1:]
		case .Mountpoint_ID_Alias:
			rows[1].mountpoint_id = f.mount.mountpoint_id
			late.associations = rows[1:]
		case .Whole_Lingers: late.devices = devices[:1]
		case .Volume_Lingers: late.devices = devices[1:2]
		case .Partition_Lingers: late.devices = devices[2:3]
		case .Node_Alias:
			devices[3].id = f.mount.volume_device_id
			late.devices = devices[3:]
		case .Failed_Exit: execution.exit_code = 4
		case .Authority: execution.authority_current = false
		case .Timeout: execution.state = .Timed_Out
		case .Cleanup: execution.cleanup_clean = false
		case .Not_Started: execution.state = .Not_Started
		case .Unknown_With_No_Post:
			execution.state = .Unknown
			late.coverage = .Unavailable
		case .Wrong_Child_Call: execution.invocation = owned.attachment.invocation
		}
		r = tool_mount_after_detach(&detach, owned, retained, supplied, execution, early, late, closed)
		want := complete
		want_execution, want_evidence := Tool_Error.None, Tool_Error.Recovery_Required
		switch fault {
		case .No_Verification, .Wrong_Verification, .Readers, .Wrong_Vector:
		case .Before_Changed, .After_Unavailable, .Wrong_Directory, .Still_Mounted:
			want = {}
		case .Still_Associated, .Whole_Lingers, .Volume_Lingers, .Partition_Lingers, .Node_Alias:
			want.device_detached = false
		case .Replaced, .Mountpoint_ID_Alias:
			want.unmounted, want.device_detached = false, false
		case .Failed_Exit, .Not_Started: want_execution, want_evidence = .Failed, .None
		case .Authority: want_execution, want_evidence = .Authority, .None
		case .Timeout: want_execution, want_evidence = .Timeout, .None
		case .Cleanup: want_execution, want_evidence = .Recovery_Required, .None
		case .Unknown_With_No_Post:
			want = {}
			want_execution = .Recovery_Required
		case .Wrong_Child_Call: want_execution, want_evidence = .Identity, .None
		}
		testing.expectf(t, r.call == inv.id && r.may_have_started == (fault != .Not_Started),
			"%v: call=%v may_have_started=%v", fault, r.call, r.may_have_started)
		testing.expectf(t, r.receipt == (Tool_Receipt{}) && r.recovery_required,
			"%v: receipt=%v recovery_required=%v", fault, r.receipt, r.recovery_required)
		testing.expectf(t, r.disappearance == want,
			"%v: disappearance=%v expected=%v", fault, r.disappearance, want)
		testing.expectf(t, r.execution_error == want_execution && r.evidence_error == want_evidence,
			"%v: execution=%v expected=%v evidence=%v expected=%v",
			fault, r.execution_error, want_execution, r.evidence_error, want_evidence)
	}
}

@(test)
native_mount_whole_disk_filesystem_is_one_node :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	if !tool_mount_test_init(t, &test) do return
	test.associations[0].volume_device = test.associations[0].device
	test.associations[0].volume_device_id = test.associations[0].device_id
	test.devices[0].kind = .Whole_Filesystem
	test.after.devices = test.devices[:1]
	xml :: FAKE_PLIST_HEAD + "<dict><key>dev-entry</key><string>/dev/disk77</string>" +
		"<key>mount-point</key><string>/offline fixture/m &amp; n</string>" +
		"<key>volume-kind</key><string>hfs</string></dict>" + FAKE_PLIST_TAIL
	e := fixture_exec(&test.f, &test.inv, xml)
	r := tool_mount_after_attach(&test.inv, e, test.before, test.after)
	testing.expect(t, r.execution_error == .None && r.evidence_error == .None && !r.recovery_required)
	testing.expect(t, r.receipt.attachment != {} && r.receipt.attachment.device_id == r.receipt.attachment.volume_device_id)
	test.devices[0].kind = .Whole
	r = tool_mount_after_attach(&test.inv, e, test.before, test.after)
	testing.expect(t, r.receipt == {} && r.ownership == {} && r.recovery_required)
}
