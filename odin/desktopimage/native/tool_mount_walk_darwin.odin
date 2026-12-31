package imagenative

import di ".."
import dd "../../desktopdelivery"

@(private)
Tool_Mount_Walk_Fact :: struct {
	// Result from observe_held_mount_tree with the owner's stage, layout and
	// frozen digest, and with first-walk pins as prior on the second call.
	// This comparison borrows the tree synchronously and never copies its owner.
	tree: ^Held_Tree,
	failure: Held_Tree_Failure,
	association: Tool_Mount_Frame,
}

@(private)
Tool_Mount_Walk_Result :: struct {
	verified: Verified_Mount,
	first_failure, final_failure: Held_Tree_Failure,
	evidence_error: Tool_Error,
}

@(private)
tool_mount_walk_matches :: proc(tree: ^Held_Tree, a: Attachment, run: dd.ID, frozen: dd.Digest,
	stage: ^dd.Bundle, layout: di.Inventory_Layout,
) -> bool {
	if tree == nil || tree.phase != .Final || tree.parent_id != a.mounted_root ||
	   tree.app_id == tree.parent_id || !root_pin_valid(tree.app_id) || tree.app_id.device != tree.parent_id.device ||
	   tree.final_digest != frozen || tree.count != int(tree.final.count) {
		return false
	}
	pins := &tree.mount_pins
	if pins.run != run || pins.attempt != a.attempt || pins.request != a.request_digest ||
	   pins.frozen_digest != frozen || held_tree_identity(pins.root).id != tree.parent_id ||
	   held_tree_identity(pins.members[.App]).id != tree.app_id {
		return false
	}
	digest, err := di.inventory_subject(stage, layout, &tree.final)
	if err != .None || digest != frozen do return false

	row := 0
	for pin, slot in pins.members {
		if slot == .Ticket && layout.ticket == .Attribute {
			if pin != {} do return false
			continue
		}
		spec := held_tree_spec(slot)
		member := tree.members[row]
		if member.row != tree.final.members[row] || member.row.path != spec.path ||
		   member.id != held_tree_identity(pin).id || !root_pin_valid(member.id) ||
		   member.id.device != tree.parent_id.device || member.id == tree.parent_id {
			return false
		}
		row += 1
	}
	for unused in tree.members[row:] {
		if unused != {} do return false
	}
	return true
}

@(private)
tool_mount_walk_same_revision :: proc(first, final: ^Held_Tree) -> bool {
	if first.app_id != final.app_id || first.final != final.final || first.members != final.members ||
	   !held_tree_stable(first.mount_pins.root, final.mount_pins.root) {
		return false
	}
	for pin, slot in first.mount_pins.members {
		if !held_tree_stable(pin, final.mount_pins.members[slot]) do return false
	}
	return true
}

// Both samples and trees come from the owner on the same attachment, before
// and after the intervening mounted checks. Each mounted tool still needs its
// own bracketing samples. strict_targets records the four real code checks.
// No Verified_Mount can be obtained from tree equality or attach output alone.
@(private)
tool_mount_verify_walk :: proc(owned: Tool_Mount_Ownership, claimed: Attachment, run: dd.ID,
	stage: ^dd.Bundle, layout: di.Inventory_Layout, frozen: dd.Digest,
	first, final: Tool_Mount_Walk_Fact, strict_targets: bit_set[Tool_Target], checks: Mounted_App_Observation,
) -> (result: Tool_Mount_Walk_Result) {
	result.first_failure, result.final_failure = first.failure, final.failure
	result.evidence_error = .Identity
	if first.failure != {} || final.failure != {} || run == {} || frozen == {} ||
	   first.tree == nil || final.tree == nil || first.tree == final.tree ||
	   final.association.sample <= first.association.sample ||
	   strict_targets != {.Storage, .CLI, .Main, .App} {
		return
	}
	pre, pre_ok := tool_mount_owned_current(owned, claimed, first.association, claimed.invocation)
	post, post_ok := tool_mount_owned_current(owned, claimed, final.association, claimed.invocation)
	if !pre_ok || !post_ok || pre != post || checks.mount != post ||
	   !tool_mount_walk_matches(first.tree, claimed, run, frozen, stage, layout) ||
	   !tool_mount_walk_matches(final.tree, claimed, run, frozen, stage, layout) ||
	   !tool_mount_walk_same_revision(first.tree, final.tree) {
		return
	}
	result.verified, result.evidence_error = verify_mounted_app(claimed, owned.authority, frozen, checks)
	return
}
