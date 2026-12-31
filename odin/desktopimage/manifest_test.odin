#+test
package desktopimage

import dd "../desktopdelivery"
import "core:mem"
import "core:testing"

@(private)
Manifest_Fixture :: struct {
	authority: Manifest_Authority,
	stage: dd.Bundle,
	submissions: Manifest_Submissions,
	fresh: Manifest_Observations,
	checksum: Image_Checksum,
}

@(private)
manifest_fixture :: proc(t: ^testing.T, layout := App_Ticket_Layout.Separate_File) -> Manifest_Fixture {
	f: Manifest_Fixture
	f.authority.request = {
		namespace = .Release, request = {0 = 0x11}, attempt = {0 = 0x12},
		build = {{0 = 0x13}, {0 = 0x14}}, bundle = {{0 = 0x15}, {0 = 0x16}},
		stage_tree = {0 = 0x17}, policy = {0 = 0x18},
		revision = "1234567890abcdef1234567890abcdef12345678",
		version = "1.2.3", target = "darwin-arm64", build_number = 0x0102030405060708,
	}
	f.authority.policy = {
		digest = {0 = 0x18}, leaf = {0 = 0x19}, trust = .Developer_ID_Application, domains = .None,
		signer = "Developer ID Application: Fixture (TEAM123456)", team = "TEAM123456",
		identifiers = {
			.Storage = "org.fixture.storage", .CLI = "org.fixture.cli",
			.Main = "com.tacogips.noko.app", .Outer = "com.tacogips.noko.app", .Image = "org.fixture.dmg",
		},
		entitlements = {.Storage = {0 = 0x20}, .CLI = {0 = 0x21}, .Main = {0 = 0x22}, .Outer = {0 = 0x23}, .Image = {0 = 0x24}},
		app_layout = {ticket = layout}, image_layout = .Embedded,
	}
	f.stage = {
		build_digest = {0 = 0x14}, version = "1.2.3", build_number = 0x0102030405060708,
		tree_digest = {0 = 0x17},
		members = {
			{"Contents", .Directory, .App, 0o755, 0, {}},
			{"Contents/Info.plist", .Plist, .App, 0o644, 105, {0 = 0x31}},
			{"Contents/MacOS", .Directory, .App, 0o755, 0, {}},
			{"Contents/MacOS/noko", .Executable, .CLI, 0o755, 120, {0 = 0x32}},
			{"Contents/MacOS/noko-app", .Executable, .App, 0o755, 121, {0 = 0x33}},
			{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755, 122, {0 = 0x34}},
			{"Contents/Resources", .Directory, .App, 0o755, 0, {}},
			{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644, 125, {0 = 0x35}},
		},
	}
	members := [12]Inventory_Member{
		{"", .Directory, .App, 0o755, 0, {}},
		{"Contents", .Directory, .App, 0o755, 0, {}},
		{"Contents/_CodeSignature", .Directory, .App, 0o755, 0, {}},
		{"Contents/_CodeSignature/CodeResources", .Seal, .App, 0o644, 280, {0 = 0x44}},
		{"Contents/Info.plist", .Plist, .App, 0o644, 105, {0 = 0x31}},
		{"Contents/MacOS", .Directory, .App, 0o755, 0, {}},
		{"Contents/MacOS/noko", .Executable, .CLI, 0o755, 220, {0 = 0x41}},
		{"Contents/MacOS/noko-app", .Executable, .App, 0o755, 221, {0 = 0x42}},
		{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755, 222, {0 = 0x43}},
		{"Contents/Resources", .Directory, .App, 0o755, 0, {}},
		{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644, 125, {0 = 0x35}},
		{"Contents/CodeResources", .Ticket, .App, 0o644, 500, {0 = 0x45}},
	}
	attrs := [1]Inventory_Attribute{{"", "org.fixture.ticket", 500, {0 = 0x45}}}
	walk, xattrs := members[:], ([]Inventory_Attribute)(nil)
	if layout == .Attribute {
		walk, xattrs = members[:11], attrs[:]
		f.authority.policy.app_layout = {layout, "", "org.fixture.ticket"}
	}
	o := &f.fresh
	fixture_error: dd.Error
	o.inventory, fixture_error = freeze_inventory(&f.stage, f.authority.policy.app_layout, walk, xattrs)
	testing.expect_value(t, fixture_error, dd.Error.None)
	subject, err := inventory_subject(&f.stage, f.authority.policy.app_layout, &o.inventory)
	testing.expect_value(t, err, dd.Error.None)
	f.submissions = {
		{{0 = 0x11}, {0 = 0x12}, {0 = 0x51}, .App_Zip, {2_100, {0 = 0x61}}, .Accepted},
		{{0 = 0x11}, {0 = 0x12}, {0 = 0x52}, .Signed_Image, {3_100, {0 = 0x62}}, .Accepted},
	}
	o.image = {4_100, {0 = 0x63}}
	o.asset = "noko-app-1.2.3-darwin-arm64.dmg"
	o.app_ticket = {{0 = 0x51}, subject, .Passed}
	o.image_ticket = {{0 = 0x52}, {0 = 0x63}, .Passed}
	o.app_assessment = {.Execute, subject, .Passed}
	o.image_assessment = {.Open_Primary_Signature, {0 = 0x63}, .Passed}
	subjects := [Code_Target]dd.Digest{.Storage = {0 = 0x43}, .CLI = {0 = 0x41}, .Main = {0 = 0x42}, .Outer = subject, .Image = {0 = 0x63}}
	for target in Code_Target {
		p := &f.authority.policy
		o.signatures[target] = {
			target, p.signer, p.team, p.identifiers[target], p.leaf,
			p.entitlements[target], subjects[target], .Developer_ID_Application,
			.Empty, .Passed, target != .Image,
		}
	}
	f.checksum, fixture_error = image_checksum("1.2.3", o.asset, o.image)
	testing.expect_value(t, fixture_error, dd.Error.None)
	o.sidecar = dd.digest_bytes(f.checksum.bytes[:f.checksum.size])
	return f
}

@(private)
manifest_fixture_encode :: proc(t: ^testing.T, f: ^Manifest_Fixture) -> ([]u8, dd.Digest) {
	m, err := make_image_manifest(&f.authority, &f.stage, f.submissions, &f.fresh)
	testing.expect_value(t, err, dd.Error.None)
	record, pin, encode_error := encode_image_manifest(&m, &f.authority, &f.stage, context.allocator)
	testing.expect_value(t, encode_error, dd.Error.None)
	return record, pin
}

// Independent fixed-order fixture digests, from a separate big-endian writer.
@(private)
MANIFEST_FIXTURE_PINS :: [2]dd.Digest{
	{
		0xe1, 0xdf, 0xec, 0x2d, 0x45, 0x1b, 0xcf, 0x1f, 0x5d, 0x90, 0xf9, 0x49, 0x59, 0xab, 0xee, 0x04,
		0xe9, 0x97, 0xe5, 0xef, 0x90, 0x5a, 0xda, 0x50, 0x40, 0x14, 0xe4, 0x2e, 0x3f, 0xe4, 0x4f, 0xc3,
	},
	{
		0xce, 0x1a, 0xe0, 0x09, 0xfa, 0x94, 0xf3, 0x02, 0x73, 0x1c, 0x85, 0xef, 0xca, 0x4b, 0x2f, 0x80,
		0x1b, 0xb1, 0x80, 0xd5, 0x20, 0xe8, 0x68, 0x2e, 0xd7, 0x45, 0xcf, 0x1b, 0xb6, 0xd1, 0xb4, 0xa8,
	},
}

@(test)
image_manifest_canonical_release_and_attribute_layout :: proc(t: ^testing.T) {
	for layout, i in ([2]App_Ticket_Layout{.Separate_File, .Attribute}) {
		f := manifest_fixture(t, layout)
		record, pin := manifest_fixture_encode(t, &f)
		defer delete(record)
		if !testing.expect(t, len(record) >= 340) do return
		sidecar := f.checksum.bytes[:f.checksum.size]
		testing.expect_value(t, string(sidecar),
			"6300000000000000000000000000000000000000000000000000000000000000  noko-app-1.2.3-darwin-arm64.dmg\n")
		testing.expect_value(t, string(record[:25]), "\x00\x00\x00\x15noko.desktop.image.v1")
		testing.expect_value(t, string(record[303:311]), "\x01\x02\x03\x04\x05\x06\x07\x08")
		pins := MANIFEST_FIXTURE_PINS
		testing.expect_value(t, pin, pins[i])
		testing.expect_value(t, pin, dd.digest_bytes(record))
		decoded, err := decode_image_manifest(record, pin, &f.authority, &f.stage)
		testing.expect_value(t, err, dd.Error.None)
		testing.expect_value(t, decoded.observations, f.fresh)
		testing.expect_value(t, decoded.submissions, f.submissions)
		again, again_pin, encode_error := encode_image_manifest(&decoded, &f.authority, &f.stage, context.allocator)
		defer delete(again)
		testing.expect_value(t, encode_error, dd.Error.None)
		testing.expect_value(t, again_pin, pin)
		testing.expect_value(t, string(again), string(record))
		testing.expect_value(t, verify_release_manifest(record, pin, &f.authority, &f.stage,
			f.submissions, &f.fresh, sidecar), dd.Error.None)
	}
}

@(test)
image_manifest_rejects_rehashed_wire_corruption :: proc(t: ^testing.T) {
	f := manifest_fixture(t)
	record, pin := manifest_fixture_encode(t, &f)
	defer delete(record)
	if !testing.expect(t, len(record) >= 350) do return
	for cut in 0 ..< len(record) {
		prefix := record[:cut]
		decoded, err := decode_image_manifest(prefix, dd.digest_bytes(prefix), &f.authority, &f.stage)
		testing.expectf(t, err != .None && decoded == (Image_Manifest{}), "prefix length %d: %v", cut, err)
	}
	mutated, alloc_error := make([]u8, len(record)+1)
	if !testing.expect(t, alloc_error == nil) do return
	defer delete(mutated)
	copy(mutated, record)
	for length in ([2]int{len(mutated), 0}) {
		_, err := decode_image_manifest(mutated[:length], dd.digest_bytes(mutated[:length]), &f.authority, &f.stage)
		testing.expect_value(t, err, dd.Error.Record)
	}
	oversized, oversized_error := make([]u8, IMAGE_MANIFEST_MAX_BYTES+1)
	if !testing.expect(t, oversized_error == nil) do return
	defer delete(oversized)
	_, bounds := decode_image_manifest(oversized, pin, &f.authority, &f.stage)
	testing.expect_value(t, bounds, dd.Error.Bounds)

	// Offsets below follow the authored wire field widths, independent of its reader.
	for at in ([8]int{3, 25, 26, 58, 74, 311, 312, 313}) {
		mutated[at] ~= 0xff
		_, err := decode_image_manifest(mutated[:len(record)], dd.digest_bytes(mutated[:len(record)]), &f.authority, &f.stage)
		testing.expectf(t, err != .None, "mutation at %d", at)
		mutated[at] = record[at]
	}
	_, wrong_pin := decode_image_manifest(record, {0 = 0x01}, &f.authority, &f.stage)
	testing.expect_value(t, wrong_pin, dd.Error.Pin)
}

@(test)
image_manifest_rejects_foreign_authority_and_evidence :: proc(t: ^testing.T) {
	f := manifest_fixture(t)
	record, pin := manifest_fixture_encode(t, &f)
	defer delete(record)
	for i in 0 ..< 13 {
		a := f.authority
		switch i {
		case 0: a.request.request = {0 = 0x71}
		case 1: a.request.attempt = {0 = 0x72}
		case 2: a.request.build.generation = {0 = 0x73}
		case 3: a.request.bundle.digest = {0 = 0x74}
		case 4: a.request.stage_tree = {0 = 0x75}
		case 5: a.request.revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		case 6: a.request.target = "darwin_arm64"
		case 7: a.policy.leaf = {0 = 0x76}
		case 8: a.policy.trust = .Invalid
		case 9: a.policy.identifiers[.Storage] = "wrong.identifier"
		case 10: a.policy.domains = .Configured
		case 11: a.request.build_number += 1
		case 12: a.policy.team = "DIFF123456"
		}
		decoded, err := decode_image_manifest(record, pin, &a, &f.stage)
		testing.expectf(t, err != .None && decoded == (Image_Manifest{}), "authority %d: %v", i, err)
	}

	sidecar := f.checksum.bytes[:f.checksum.size]
	for i in 0 ..< 14 {
		o := f.fresh
		s := f.submissions
		switch i {
		case 0: s.app, s.image = s.image, s.app
		case 1: s.app.attempt = {0 = 0x81}
		case 2: s.image.id = s.app.id
		case 3: s.image.input.length += 1
		case 4: o.image.length -= 1
		case 5: o.image.digest = f.submissions.image.input.digest
		case 6: o.app_ticket.submission = s.image.id
		case 7: o.image_ticket.validation = .Invalid
		case 8: o.app_assessment.kind = .Open_Primary_Signature
		case 9: o.signatures[.Storage].timestamp = .Invalid
		case 10: o.signatures[.CLI].effective = .Invalid
		case 11: o.signatures[.Main].identifier = "wrong.identifier"
		case 12: o.inventory.members[6].digest = {0 = 0x82}
		case 13: o.sidecar = {0 = 0x83}
		}
		err := verify_release_manifest(record, pin, &f.authority, &f.stage, s, &o, sidecar)
		testing.expectf(t, err != .None, "observation %d accepted", i)
		// A distinct, independently observed positive input length can be valid
		// production evidence; a verifier must still reject it against this record.
		if i == 3 || i == 4 do continue
		m, make_error := make_image_manifest(&f.authority, &f.stage, s, &o)
		testing.expectf(t, make_error != .None && m == (Image_Manifest{}), "manifest observation %d: %v", i, make_error)
	}
	testing.expect_value(t, verify_release_manifest(record, pin, &f.authority, &f.stage, f.submissions,
		&f.fresh, sidecar[:len(sidecar)-1]), dd.Error.Record)
}

@(test)
image_manifest_binds_handoff_and_refuses_fixture_namespace :: proc(t: ^testing.T) {
	f := manifest_fixture(t)
	record, pin := manifest_fixture_encode(t, &f)
	defer delete(record)
	sidecar := f.checksum.bytes[:f.checksum.size]
	destination := Manifest_Destination{{16, 17}, "Noko release"}
	approval := Manifest_Handoff_Binding{
		f.authority.request.request, pin, f.authority.request.attempt,
		f.fresh.asset, f.fresh.image, destination,
	}
	testing.expect_value(t, verify_release_handoff(record, pin, &f.authority, &f.stage, f.submissions,
		&f.fresh, sidecar, approval, destination), dd.Error.None)
	for i in 0 ..< 8 {
		a, d := approval, destination
		switch i {
		case 0: a = {}
		case 1: a.request = {0 = 0x91}
		case 2: a.attempt = {0 = 0x92}
		case 3: a.manifest = {0 = 0x93}
		case 4: a.asset = "noko-app-1.2.4-darwin-arm64.dmg"
		case 5: a.image.length += 1
		case 6: d.parent.inode += 1
		case 7: d.leaf = "../copy"
		}
		testing.expect_value(t, verify_release_handoff(record, pin, &f.authority, &f.stage, f.submissions,
			&f.fresh, sidecar, a, d), dd.Error.Authority)
	}

	f.authority.request.namespace = .Fixture
	fixture_record, fixture_pin := manifest_fixture_encode(t, &f)
	defer delete(fixture_record)
	testing.expect_value(t, verify_image_manifest(fixture_record, fixture_pin, &f.authority, &f.stage,
		f.submissions, &f.fresh, sidecar), dd.Error.None)
	testing.expect_value(t, verify_release_manifest(fixture_record, fixture_pin, &f.authority, &f.stage,
		f.submissions, &f.fresh, sidecar), dd.Error.Authority)
	f.authority.request.namespace = .Release
	testing.expect_value(t, verify_release_manifest(fixture_record, fixture_pin, &f.authority, &f.stage,
		f.submissions, &f.fresh, sidecar), dd.Error.Authority)
}

@(private)
manifest_deny_allocation :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
image_manifest_allocation_failure_returns_no_candidate :: proc(t: ^testing.T) {
	f := manifest_fixture(t)
	m, err := make_image_manifest(&f.authority, &f.stage, f.submissions, &f.fresh)
	testing.expect_value(t, err, dd.Error.None)
	record, pin, encode_error := encode_image_manifest(&m, &f.authority, &f.stage, {procedure = manifest_deny_allocation})
	testing.expect_value(t, encode_error, dd.Error.Allocation)
	testing.expect(t, record == nil && pin == {})
}
