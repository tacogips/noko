#+test
package imagenative

import dd "../../desktopdelivery"
import "core:testing"

@(test)
native_attach_plist_rejects_ambiguous_entities :: proc(t: ^testing.T) {
	parsed, err := parse_attach_plist(transmute([]u8)string(FAKE_ATTACH_XML), FIXTURE_MOUNT)
	testing.expect_value(t, err, Tool_Error.None)
	testing.expect_value(t, parsed, Attach_Plist{"/dev/disk77", "/dev/disk77s2"})
	malformed := [?]string{
		FAKE_ATTACH_XML + "<plist/>", FAKE_ATTACH_XML + "\x00", FAKE_ATTACH_XML + "\xff", "bplist00",
		"<!DOCTYPE plist [<!ENTITY bad SYSTEM \"file:///offline\">]>" + FAKE_ATTACH_XML,
		"<plist version=\"1.0\"><dict><key>system-entities</key><dict/></dict></plist>",
		FAKE_PLIST_HEAD + FAKE_HFS + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS + FAKE_HFS + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_DISK + FAKE_HFS + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_EFI + FAKE_EFI + FAKE_HFS + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk78s1</string><key>content-hint</key><string>EFI</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s3</string><key>mount-point</key><string>/elsewhere</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s3</string><key>content-hint</key><string>Apple_HFS</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s3</string><key>content-hint</key><string>EFI</string>" +
			"<key>unmapped-content-hint</key><string>Apple_partition_map</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s3</string><key>dev-entry</key><string>/dev/disk77s4</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><integer>77</integer></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s4294967296</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s01</string><key>content-hint</key><string>EFI</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS +
			"<dict><key>dev-entry</key><string>/dev/disk77s5</string><key>extra</key><string>EFI</string></dict>" + FAKE_PLIST_TAIL,
		FAKE_PLIST_HEAD + FAKE_DISK + FAKE_HFS + "</array><key>system-entities</key><array/></dict></plist>",
		FAKE_PLIST_HEAD + FAKE_DISK + "<dict><key>dev-entry</key><string>/dev/disk77s2</string>" +
			"<key>mount-point</key><string>/offline fixture/m &evil; n</string></dict>" + FAKE_PLIST_TAIL,
	}
	for raw, i in malformed {
		got, invalid := parse_attach_plist(transmute([]u8)raw, FIXTURE_MOUNT)
		testing.expectf(t, invalid == .Malformed && got == (Attach_Plist{}), "case %d: %v", i, invalid)
	}
	_, wrong_path := parse_attach_plist(transmute([]u8)string(FAKE_ATTACH_XML), FIXTURE_ROOT + "/m & n alias")
	testing.expect_value(t, wrong_path, Tool_Error.Malformed)
	allocator := context.allocator
	large, alloc_err := make([]u8, MAX_TOOL_STREAM+1, allocator)
	if !testing.expect(t, alloc_err == nil) do return
	defer delete(large, allocator)
	_, overflow := parse_attach_plist(large[:], FIXTURE_MOUNT)
	testing.expect_value(t, overflow, Tool_Error.Bounds)
}

@(test)
native_mount_verification_and_detach_are_separate :: proc(t: ^testing.T) {
	for scope in Tool_Scope {
		if scope == .Invalid do continue
		f := fixture()
		f.authority.scope = scope
		attach_intent := Tool_Intent{.Attach, .DMG, false}
		pre := fixture_preflight(&f, .Hdiutil, 1, f.dmg)
		pre.mountpoint_fresh = false
		_, denied := build_tool(&f.policy, f.authority, f.paths, attach_intent, pre)
		testing.expect_value(t, denied, Tool_Error.Identity)
		pre.mountpoint_fresh = true
		attach, err := build_tool(&f.policy, f.authority, f.paths, attach_intent, pre)
		if !testing.expect_value(t, err, Tool_Error.None) do return
		expect_vector(t, &attach, {
			"/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", FIXTURE_MOUNT, FIXTURE_DMG,
		})
		execution := fixture_exec(&f, &attach, FAKE_ATTACH_XML)
		Attach_Control :: enum { Image, Path, Device, Volume, Mountpoint_ID, Root, Writable, Duplicate_FS, Missing_FS }
		for control in Attach_Control {
			actual := f.mount
			switch control {
			case .Image:         actual.image.digest[0] += 1
			case .Path:          actual.mountpoint = FIXTURE_ROOT + "/other"
			case .Device:        actual.device = "/dev/disk78"
			case .Volume:        actual.volume_device = "/dev/disk77s1"
			case .Mountpoint_ID: actual.mountpoint_id.inode += 1
			case .Root:          actual.mounted_root = actual.mountpoint_id
			case .Writable:      actual.read_only = false
			case .Duplicate_FS:  actual.unique_filesystem = false
			case .Missing_FS:    actual.mounted = false
			}
			receipt, refused := interpret_tool_result(&attach, execution, {mount = actual})
			testing.expectf(t, refused == .Identity && receipt == (Tool_Receipt{}), "%v: %v", control, refused)
		}
		attached, attach_err := interpret_tool_result(&attach, execution, {mount = f.mount})
		if !testing.expect_value(t, attach_err, Tool_Error.None) do return
		testing.expect_value(t, attached.attachment.device, "/dev/disk77")
		testing.expect_value(t, attached.attachment.volume_device, "/dev/disk77s2")
		testing.expect_value(t, attached.attachment.image, f.dmg)
		testing.expect_value(t, attached.attachment.scope, scope)
		testing.expect_value(t, attached.attachment.mounted_root, f.mount.mounted_root)

		detach_intent := Tool_Intent{.Detach, .DMG, false}
		detach_pre := fixture_preflight(&f, .Hdiutil, 4)
		detach_pre.attachment = attached.attachment
		detach_pre.current_mount = f.mount
		_, err = build_tool(&f.policy, f.authority, f.paths, detach_intent, detach_pre)
		testing.expect_value(t, err, Tool_Error.Identity)

		mounted_paths := f.paths
		mounted_paths.app = FIXTURE_MOUNT + "/Noko.app"
		assess_pre := fixture_preflight(&f, .Spctl, 3)
		assess_pre.attachment = attached.attachment
		assess_pre.current_mount = f.mount
		assess, assess_err := build_tool(&f.policy, f.authority, mounted_paths, {.Assess, .App, true}, assess_pre)
		if !testing.expect_value(t, assess_err, Tool_Error.None) do return
		expect_vector(t, &assess, {"/usr/sbin/spctl", "--assess", "--type", "execute", FIXTURE_MOUNT + "/Noko.app"})
		_, refused := build_tool(&f.policy, f.authority, f.paths, {.Assess, .App, true}, assess_pre)
		testing.expect_value(t, refused, Tool_Error.Identity)
		_, refused = build_tool(&f.policy, f.authority, mounted_paths, {.Staple, .App, true}, assess_pre)
		testing.expect_value(t, refused, Tool_Error.Invalid)
		_, refused = interpret_tool_result(&assess, fixture_exec(&f, &assess))
		testing.expect_value(t, refused, Tool_Error.Identity)
		_, assessed := interpret_tool_result(&assess, fixture_exec(&f, &assess), {mount = f.mount})
		testing.expect_value(t, assessed, Tool_Error.None)

		frozen := dd.Digest{0 = 42}
		app := Mounted_App_Observation{
			mount = f.mount, inventory = frozen, only_noko_app = true, strict_code = true, resource_seal = true,
			empty_entitlements = true, ticket = true, assessed = true,
		}
		Verify_Control :: enum { Inventory, Root, Extra_Entry, Code, Seal, Entitlements, Ticket, Assessment }
		for control in Verify_Control {
			actual := app
			switch control {
			case .Inventory:    actual.inventory[0] += 1
			case .Root:         actual.mount.mounted_root.inode += 1
			case .Extra_Entry:  actual.only_noko_app = false
			case .Code:         actual.strict_code = false
			case .Seal:         actual.resource_seal = false
			case .Entitlements: actual.empty_entitlements = false
			case .Ticket:       actual.ticket = false
			case .Assessment:   actual.assessed = false
			}
			verified, bad := verify_mounted_app(attached.attachment, f.authority, frozen, actual)
			testing.expectf(t, bad == .Identity && verified == (Verified_Mount{}), "%v: %v", control, bad)
		}
		verified, verify_err := verify_mounted_app(attached.attachment, f.authority, frozen, app)
		if !testing.expect_value(t, verify_err, Tool_Error.None) do return

		detach_pre.verified_mount = verified
		detach_pre.current_mount.device_id.inode += 1
		_, err = build_tool(&f.policy, f.authority, f.paths, detach_intent, detach_pre)
		testing.expect_value(t, err, Tool_Error.Identity)
		detach_pre.current_mount = f.mount
		wrong_scope := f.authority
		wrong_scope.scope = .Candidate if scope == .Production else .Production
		_, err = build_tool(&f.policy, wrong_scope, f.paths, detach_intent, detach_pre)
		testing.expect_value(t, err, Tool_Error.Identity)
		detach, detach_err := build_tool(&f.policy, f.authority, f.paths, detach_intent, detach_pre)
		if !testing.expect_value(t, detach_err, Tool_Error.None) do return
		expect_vector(t, &detach, {"/usr/bin/hdiutil", "detach", "/dev/disk77"})
		detach_result := fixture_exec(&f, &detach)
		detach_observation := Tool_Observation{detach = {
			attachment = attached.attachment, mountpoint_id = f.mount.mountpoint_id, unmounted = true, device_detached = true,
		}}
		clean, complete := interpret_tool_result(&detach, detach_result, detach_observation)
		testing.expect_value(t, complete, Tool_Error.None)
		testing.expect_value(t, clean.detached, attached.attachment)
		detach_result.mount_before.volume_device_id.inode += 1
		_, complete = interpret_tool_result(&detach, detach_result, detach_observation)
		testing.expect_value(t, complete, Tool_Error.Identity)
		detach_result.mount_before = f.mount
		detach_observation.detach.attachment.device_id.inode += 1
		_, complete = interpret_tool_result(&detach, detach_result, detach_observation)
		testing.expect_value(t, complete, Tool_Error.Recovery_Required)
		detach_observation.detach.attachment = attached.attachment
		detach_observation.detach.unmounted = false
		_, complete = interpret_tool_result(&detach, detach_result, detach_observation)
		testing.expect_value(t, complete, Tool_Error.Recovery_Required)
		detach_observation.detach.unmounted = true
		detach_result.cleanup_clean = false
		_, complete = interpret_tool_result(&detach, detach_result, detach_observation)
		testing.expect_value(t, complete, Tool_Error.Recovery_Required)
	}
}
