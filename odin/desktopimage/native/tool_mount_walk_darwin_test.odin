#+test

package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:sys/posix"
import "core:testing"

@(private)
tool_mount_test_tree :: proc(t: ^testing.T, tree: ^Held_Tree, stage: ^dd.Bundle,
	a: Attachment, layout: di.Inventory_Layout, run: dd.ID,
) -> bool {
	tree.phase, tree.parent_id = .Final, a.mounted_root
	tree.app_id = {a.mounted_root.device, 10}
	tree.mount_pins = {run = run, attempt = a.attempt, request = a.request_digest}
	tree.mount_pins.root.st_dev = posix.dev_t(a.mounted_root.device)
	tree.mount_pins.root.st_ino = posix.ino_t(a.mounted_root.inode)
	rows: [di.MAX_FINAL_MEMBERS]di.Inventory_Member
	stage_index := 0
	for spec, slot in HELD_TREE_LAYOUT {
		if slot == .Ticket && layout.ticket == .Attribute do continue
		mode := spec.mode
		row := di.Inventory_Member{path = spec.path, kind = spec.kind, mode = mode, role = spec.role}
		if spec.kind != .Directory {
			row.length = 100
			row.digest[0] = u8(int(slot) + 1)
		}
		if slot != .App && slot != .Signature && slot != .Seal && slot != .Ticket {
			kind: dd.Member_Kind
			#partial switch spec.kind {
			case .Directory: kind = .Directory
			case .Executable: kind = .Executable
			case .Plist: kind = .Plist
			case .Icon: kind = .Icon
			case: return false
			}
			stage.members[stage_index] = {
				name = spec.path, kind = kind, role = spec.role, mode = mode, length = row.length, digest = row.digest,
			}
			stage_index += 1
		}
		id := dd.Root_ID{tree.app_id.device, tree.app_id.inode + u64(slot)}
		tree.mount_pins.members[slot].st_dev = posix.dev_t(id.device)
		tree.mount_pins.members[slot].st_ino = posix.ino_t(id.inode)
		tree.members[tree.count] = {row, id}
		rows[tree.count] = row
		tree.count += 1
	}
	attr := [1]di.Inventory_Attribute{{layout.attribute_path, layout.attribute_name, 9, {0 = 88}}}
	members := rows[:tree.count]
	attrs := attr[:] if layout.ticket == .Attribute else nil
	final, err := di.freeze_inventory(stage, layout, members, attrs)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	tree.final = final
	digest, hashed := di.inventory_subject(stage, layout, &tree.final)
	tree.final_digest, tree.mount_pins.frozen_digest = digest, digest
	return testing.expect_value(t, hashed, dd.Error.None)
}

@(test)
native_mount_verified_walk_binds_ticket_and_local_revision :: proc(t: ^testing.T) {
	test: Tool_Mount_Test
	owned, initialized := tool_mount_test_owned(t, &test)
	if !initialized do return
	a := owned.attachment
	run := dd.ID{0 = 33}
	for layout in ([?]di.Inventory_Layout{
		{ticket = .Separate_File},
		{.Attribute, "Contents/_CodeSignature/CodeResources", "org.noko.fixture-ticket"},
	}) {
		stage: dd.Bundle
		tree: Held_Tree
		if !tool_mount_test_tree(t, &tree, &stage, a, layout, run) do return
		// Fixture values contain no owned allocations. The two independent
		// samples start equal and the matrix mutates the second one.
		later := tree
		before, after := test.after, test.after
		before.sample, after.sample = 20, 30
		first := Tool_Mount_Walk_Fact{&tree, {}, before}
		final := Tool_Mount_Walk_Fact{&later, {}, after}
		signatures := bit_set[Tool_Target]{.Storage, .CLI, .Main, .App}
		checks := Mounted_App_Observation{
			mount = test.f.mount, only_noko_app = true, strict_code = true, resource_seal = true,
			empty_entitlements = true, ticket = true, assessed = true, inventory = tree.final_digest,
		}
		r := tool_mount_verify_walk(owned, a, run, &stage, layout, tree.final_digest, first, final, signatures, checks)
		testing.expect(t, r.evidence_error == .None && r.verified == (Verified_Mount{a, tree.final_digest}))

		Fault :: enum {
			Mounted_Once, Walk_Once, Same_Frame, Partial_Post, Extra_Member, Different_Inventory,
			Root_Revision, Member_Revision, Member_ID, Run, Request, Attempt, Frozen, Wrong_Layout,
			Unexpected_Ticket_Metadata, Missing_Ticket, Missing_Seal, Missing_Check, Extra_Check,
			Not_Only_App, Entitlements, Assessment, First_Error, Checked_Close, Foreign_Root,
		}
		for fault in Fault {
			second := tree
			mutated := final
			mutated.tree = &second
			early, code, measured, selected := first, signatures, checks, layout
			switch fault {
			case .Mounted_Once: mutated.association = {}
			case .Walk_Once: mutated.tree = first.tree
			case .Same_Frame: mutated.association = first.association
			case .Partial_Post: mutated.association.coverage = .Partial
			case .Extra_Member: second.count += 1
			case .Different_Inventory: second.final.members[1].mode = 0o777
			case .Root_Revision: second.mount_pins.root.st_gen += 1
			case .Member_Revision: second.mount_pins.members[.Seal].st_ctim.tv_sec += 1
			case .Member_ID: second.mount_pins.members[.Seal].st_ino += 1
			case .Run: second.mount_pins.run[0] += 1
			case .Request: second.mount_pins.request[0] += 1
			case .Attempt: second.mount_pins.attempt[0] += 1
			case .Frozen: second.mount_pins.frozen_digest[0] += 1
			case .Wrong_Layout:
				selected = {ticket = .Separate_File} if layout.ticket == .Attribute else {.Attribute, "Contents", "org.noko.fixture"}
			case .Unexpected_Ticket_Metadata: second.final.attribute.name = "org.noko.foreign"
			case .Missing_Ticket: measured.ticket = false
			case .Missing_Seal: measured.resource_seal = false
			case .Missing_Check: code -= {.Main}
			case .Extra_Check: code += {.DMG}
			case .Not_Only_App: measured.only_noko_app = false
			case .Entitlements: measured.empty_entitlements = false
			case .Assessment: measured.assessed = false
			case .First_Error: early.failure = {primary = .Membership}
			case .Checked_Close: mutated.failure = {primary = .Pin, cleanup = .IO}
			case .Foreign_Root: measured.mount.mounted_root.inode += 1
			}
			r = tool_mount_verify_walk(owned, a, run, &stage, selected, tree.final_digest, early, mutated, code, measured)
			testing.expectf(t, r.evidence_error == .Identity && r.verified == (Verified_Mount{}),
				"%v %v", layout.ticket, fault)
			testing.expect_value(t, r.first_failure, early.failure)
			testing.expect_value(t, r.final_failure, mutated.failure)
		}
	}
}
