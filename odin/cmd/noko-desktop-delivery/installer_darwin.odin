#+build darwin
package main

import "core:mem"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

refused :: proc(err: dd.Error) -> dd.Outcome {
	decision := dd.Decision.Malformed
	if err == .Authority do decision = .Unauthorized
	if err == .Busy do decision = .Busy
	if err == .Pin || err == .Identity || err == .Image || err == .Icon do decision = .Mismatch
	if err == .Stale do decision = .Stale
	if err == .Recovery_Required {
		return {decision = .Recovery_Required, primary = err, publication = .Recovery_Required}
	}
	return {decision = decision, primary = err, publication = .Unchanged}
}

with_cleanup :: proc(outcome: dd.Outcome, err: dd.Error) -> dd.Outcome {
	out := outcome
	if err != .None && out.cleanup == .None do out.cleanup = err
	return out
}

succeeded :: proc(o: dd.Outcome) -> bool {
	return o.decision == .Allow && o.primary == .None && o.cleanup == .None &&
		(o.publication == .Committed || o.publication == .Unchanged)
}

install_decide :: proc(request: dd.Request, snapshot: dd.Snapshot, grant: dd.Grant) -> (dd.Step, dd.Decision) {
	if request.verb == .Status {
		// The installer holds custody and has already verified the receipt,
		// complete inventories and each occupied tree before this observation.
		if !snapshot.custody || snapshot.fenced || snapshot.journal != {} ||
		   snapshot.partial_cleanup != {} || snapshot.incomplete_candidate ||
		   snapshot.slots[.Current].pin != snapshot.state.current ||
		   snapshot.slots[.Previous].pin != snapshot.state.previous ||
		   snapshot.slots[.Candidate] != {} || snapshot.slots[.Retired_Current] != {} ||
		   snapshot.slots[.Retired_Previous] != {} {
			return {}, .Recovery_Required
		}
		return {change = {effect = .Complete}, transaction = snapshot.receipt_transaction}, .Allow
	}
	policy_grant := grant
	// The native request carries no target on recover. The pure policy binds
	// recovery to the current pin in the independently reviewed expected state.
	if request.verb == .Recover && policy_grant != {} do policy_grant.desired = request.expect.current
	return dd.decide(request, snapshot, policy_grant)
}

staged_source :: proc(workspace: ^local.Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	box, manifest, outcome := local.open_staged(workspace, pin, allocator)
	if !succeeded(outcome) do return -1, {}, outcome_error(outcome)
	app, err := open_directory(box, dd.BUNDLE_NAME, 0o755)
	bundle: dd.Bundle
	if err == .None {
		id: dd.Root_ID
		bundle, id, outcome = local.inspect_at(box, dd.BUNDLE_NAME, manifest, pin, allocator)
		st: posix.stat_t
		if !succeeded(outcome) {
			err = outcome_error(outcome)
		} else if posix.fstat(app, &st) != .OK || stat_id(st) != id {
			err = .Identity
		}
	}
	if closed := close_error(box); closed != .None do err = closed
	if err != .None {
		if closed := close_error(app); closed != .None do err = closed
		return -1, {}, err
	}
	return app, bundle, .None
}

inspect_installed :: proc(root: ^local.Root, slot: dd.Slot, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	s := (^Session)(root.installer.user)
	if !s.acquired do return {}, refused(.Authority)
	parent, _, err := local.root_descriptor(root)
	if err != .None do return {}, refused(err)
	// Stage owns the canonical sidecar. Its generation and digest are pinned
	// by the receipt. Installed slot names can move without moving the sidecar.
	manifest, read_error := staged_manifest(&s.workspace, pin, allocator)
	if read_error != .None do return {}, refused(read_error)
	bundle, _, inspected := local.inspect_at(parent, local.slot_leaf(slot), manifest, pin, allocator)
	if succeeded(inspected) && !session_current(s) do return {}, refused(.Identity)
	if !succeeded(inspected) do return {}, inspected
	if slot == .Current {
		s.version_size = copy(s.version[:], bundle.version)
		s.current_description, s.current_build_number = pin, bundle.build_number
	}
	return bundle, inspected
}

outcome_error :: proc(o: dd.Outcome) -> dd.Error {
	if o.primary != .None do return o.primary
	if o.cleanup != .None do return o.cleanup
	return .Recovery_Required
}
