#+build darwin
package main

import "core:encoding/json"
import "core:mem"
import dd "../../desktopdelivery"

Output_Tree :: struct {
	pin: string,
	device, inode: u64,
}
Output_Change :: struct {
	effect: dd.Effect,
	source, destination: dd.Slot,
	before_source, before_destination: Output_Tree,
}
Output_Action :: struct {
	action: dd.Action_Kind,
	tool: dd.Tool,
	status, requirement: string,
	arguments: []string,
}
Output_Plan :: struct {
	artifact, entitlements, cask: string,
	actions: []Output_Action,
}
Output :: struct {
	verb, status, version: string,
	build_number, sequence: u64,
	build_pin, bundle_pin, current, previous, state, tree_digest: string,
	phase: dd.Publication,
	transaction, review, provisioning: string,
	decision: dd.Decision,
	primary, cleanup: dd.Error,
	passkeys_available, recovery_required: bool,
	remaining: []dd.Slot,
	changes: []Output_Change,
	plan: Output_Plan,
}

report :: proc(request: dd.Request, result: Result, allocator: mem.Allocator) -> int {
	o := result.outcome
	preview := result.step.change.effect == .Preview && result.step.review != {}
	ok := succeeded(o) || (preview && o.decision == .Allow && o.primary == .None && o.cleanup == .None)
	out := Output{
		verb = VERBS[request.verb], status = "failed", version = result.version, build_number = result.build_number,
		sequence = o.state.sequence, decision = o.decision, primary = o.primary,
		cleanup = o.cleanup, phase = o.publication,
		provisioning = "unprovisioned", recovery_required = o.publication == .Recovery_Required,
	}
	if ok do out.status = "ok"
	if ok && preview do out.status = "preview"
	if result.provisioning == .Plan_Only do out.provisioning = "plan-only"

	build, bundle, current, previous: [97]u8
	out.build_pin = pin_text({result.build.generation, result.build.digest}, &build)
	out.bundle_pin = pin_text(result.bundle, &bundle)
	out.current = pin_text(o.state.current, &current)
	out.previous = pin_text(o.state.previous, &previous)
	state: [STATE_HEX_CAP]u8
	out.state = state_text(o.state, &state)
	transaction: [32]u8
	tx := o.transaction if o.transaction != {} else result.step.transaction
	if tx != {} do out.transaction = hex_into(transaction[:], tx[:])
	review, tree_digest: [64]u8
	review_digest := result.step.review
	content_digest := result.tree_digest
	if review_digest != {} do out.review = hex_into(review[:], review_digest[:])
	if content_digest != {} do out.tree_digest = hex_into(tree_digest[:], content_digest[:])
	slots: [len(dd.Slot)]dd.Slot
	slot_count := 0
	for slot in dd.Slot {
		if slot in o.remaining {
			slots[slot_count] = slot
			slot_count += 1
		}
	}
	out.remaining = slots[:slot_count]

	changes: [dd.MAX_CHANGES]Output_Change
	pins: [dd.MAX_CHANGES][2][97]u8
	if preview && 0 < result.step.preview_count && result.step.preview_count <= len(changes) {
		for i in 0..<result.step.preview_count {
			change := result.step.preview[i]
			changes[i] = {
				change.effect, change.source, change.destination,
				output_tree(change.before_source, &pins[i][0]), output_tree(change.before_destination, &pins[i][1]),
			}
		}
		out.changes = changes[:result.step.preview_count]
	}
	actions: [len(dd.Action_Kind)]Output_Action
	for action, i in result.plan.actions {
		actions[i] = {
			action.kind, action.tool, "pending",
			dd.action_requirement(action.kind), action.arguments,
		}
	}
	out.plan = {result.plan.artifact_name, string(result.plan.entitlements), result.cask, actions[:len(result.plan.actions)]}
	doc, err := json.marshal(out, {use_enum_names = true}, allocator)
	if err != nil || len(doc) >= dd.MAX_RECORD_BYTES {
		_ = write_output(1, "{\"status\":\"failed\",\"primary\":\"Output\"}\n")
		_ = write_output(2, "Delivery result could not be encoded.\n")
		return 1
	}
	if !write_output(1, string(doc)) || !write_output(1, "\n") do return 1
	if !ok {
		diagnostic(request.verb, o)
		return 1
	}
	return 0
}

output_tree :: proc(tree: dd.Tree, pin: ^[97]u8) -> Output_Tree {
	return {pin_text(tree.pin, pin), tree.id.device, tree.id.inode}
}

hex_into :: proc(dest, bytes: []u8) -> string {
	if len(dest) < 2*len(bytes) do return ""
	alphabet := HEX
	for b, i in bytes {
		dest[2*i], dest[2*i+1] = alphabet[b >> 4], alphabet[b & 15]
	}
	return string(dest[:2*len(bytes)])
}

pin_text :: proc(pin: dd.Bundle_Pin, dest: ^[97]u8) -> string {
	if pin == {} do return ""
	generation, digest := pin.generation, pin.digest
	hex_into(dest[:32], generation[:])
	dest[32] = ':'
	hex_into(dest[33:], digest[:])
	return string(dest[:])
}

state_text :: proc(state: dd.State, dest: ^[STATE_HEX_CAP]u8) -> string {
	if state.root == {} do return ""
	// Canonical desktopdelivery.decode_state wire format. Only observed state
	// is emitted, with presence and identities checked again on the way in.
	bytes: [STATE_HEX_CAP/2]u8
	bytes[3] = len(STATE_FORMAT)
	copy(bytes[4:], STATE_FORMAT)
	at := 4 + len(STATE_FORMAT)
	numbers := [?]u64{state.root.device, state.root.inode, state.sequence}
	for value in numbers {
		for i in 0..<8 do bytes[at+i] = u8(value >> uint(56-8*i))
		at += 8
	}
	pins := [?]dd.Bundle_Pin{state.current, state.previous}
	for pin in pins {
		if pin == {} {
			at += 1
			continue
		}
		bytes[at] = 1
		at += 1
		id, digest := pin.generation, pin.digest
		copy(bytes[at:], id[:])
		at += len(id)
		copy(bytes[at:], digest[:])
		at += len(digest)
	}
	return hex_into(dest[:], bytes[:at])
}
