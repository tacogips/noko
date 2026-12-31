#+build darwin
package desktopjobs

import "core:sync"
import wh "../workerhost"

// The owner collects this independently under serialization with delivery.
// Complete includes a verified negative walk when the slots are empty.
// Idle evidence uses no child owner or channel. Held role fields describe
// independently inspected identities or retained discrepancy evidence.
Generation_Idle :: struct {
	complete: bool,
	physical: Generation_Observation,
}

@(private = "file")
generation_idle_tree_valid :: proc(tree: ^Generation_Tree, install: wh.Desktop_File) -> bool {
	return tree.file.device == install.device && tree.contents.device == install.device &&
	       tree.macos.device == install.device && tree.contents.inode != 0 && tree.macos.inode != 0 &&
	       tree.file != install && tree.contents != install && tree.macos != install &&
	       tree.file != tree.contents && tree.file != tree.macos && tree.contents != tree.macos
}

@(private = "file")
generation_idle_pin_valid :: proc(pin: ^Generation_Pin) -> bool {
	if pin == nil {return false}
	r := pin.roots
	roots := [4]wh.Desktop_File{r.run, r.workspace, r.install, r.home}
	for id, i in roots {
		if id.device == 0 || id.inode == 0 {return false}
		for prior in roots[:i] {
			if id == prior {return false}
		}
	}
	s := &pin.status
	if r.install != s.receipt.root || !s.sidecars_ok ||
	   generation_status_fault(s, s, false) != .None {return false}
	if s.receipt.current == {} {
		return s.receipt.previous == {} && pin.app == {} && pin.cli == {}
	}
	if !generation_idle_tree_valid(&s.current, r.install) {return false}
	if s.receipt.previous != {} &&
	   (s.receipt.previous.generation == s.receipt.current.generation ||
	    s.previous.file == s.current.file || !generation_idle_tree_valid(&s.previous, r.install)) {return false}
	return pin.app.file.id.device == r.install.device && pin.cli.file.id.device == r.install.device &&
	       pin.app.file.id != pin.cli.file.id && generation_role_paths(pin) == .None &&
	       generation_image_member_bound(&pin.app, &s.current.members[4]) &&
	       generation_image_member_bound(&pin.cli, &s.current.members[3])
}

@(private = "file")
generation_idle_complete :: proc(sample: ^Generation_Idle) -> bool {
	return sample != nil && sample.complete &&
	       (sample.physical.status.result == .Clean || sample.physical.status.result == .Interrupted)
}

@(private = "file")
generation_absent_image_fault :: proc(image: ^wh.Image, cli: bool) -> Generation_Fault {
	if image.path_len != 0 || image.path != {} {return .CLI_Path if cli else .App_Path}
	if image.dev != 0 || image.ino != 0 {return .CLI_Inode if cli else .App_Inode}
	if image.sha != {} {return .CLI_Bytes if cli else .App_Bytes}
	return .None
}

@(private = "file")
generation_idle_difference :: proc(baseline: ^Generation_Pin, observed: ^Generation_Observation) -> Generation_Fault {
	occupied := baseline.status.receipt.current != {}
	status_fault := generation_status_fault(&baseline.status, &observed.status, false)
	// An empty slot can carry a residual member observation. Keep receipt
	// faults on the status path and defer its generic absent-tree fault.
	absent_tree := !occupied && observed.status.receipt.current == {} && status_fault == .Current
	if status_fault != .None && !absent_tree {return status_fault}
	if !observed.status.sidecars_ok {return .Sidecar}
	n := &observed.names
	fault := generation_roots_fault(baseline.roots, n.opened, n.named)
	if fault != .None {return fault}
	if !n.lease_contended {return .Lease}
	fault = generation_named_inventory_fault(baseline, n, occupied)
	if fault != .None {return fault}
	if occupied {
		fault = generation_image_fault(&baseline.app, &observed.app, false)
		if fault != .None {return fault}
		return generation_image_fault(&baseline.cli, &observed.cli, true)
	}
	fault = generation_absent_image_fault(&observed.app, false)
	if fault != .None {return fault}
	fault = generation_absent_image_fault(&observed.cli, true)
	if fault != .None {return fault}
	for member, i in observed.status.current.members {
		if member != {} {return generation_member_fault(Generation_Member_Kind(i + 1))}
	}
	return status_fault
}

// Delivery/input writes consume the owner's retained baseline and the
// independent idle evidence collected before the call. Acceptance only
// admits the serialized owner operation and does not apply it.
generation_delivery_idle :: proc(g: ^Generation_Guard, baseline: ^Generation_Pin,
	before: ^Generation_Idle) -> Generation_Result {
	if g == nil {return {.Refused, .Status}}
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	fault := generation_release_veto(g)
	if fault != .None {return {.Refused, fault}}
	if !generation_idle_pin_valid(baseline) || !generation_idle_complete(before) {return {.Refused, .Status}}
	return generation_delivery_decision(generation_idle_difference(baseline, &before.physical))
}

// The owner supplies both the measured pre-recovery inventory and a fresh
// post-recovery inventory under reestablished custody. The recovered pin
// comes from the retained reviewed result independently of that fresh read.
generation_reconcile_idle :: proc(g: ^Generation_Guard, baseline: ^Generation_Pin,
	before: ^Generation_Idle, recovered: ^Generation_Pin, after: ^Generation_Idle,
	review: ^Generation_Review, incumbent: Generation_Incumbent_Exit = {}) -> Generation_Result {
	if g == nil {return {.Refused, .Status}}
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	veto := generation_reconcile_veto(g, incumbent)
	if veto != .None {return {.Refused, veto}}
	if !generation_idle_pin_valid(baseline) || !generation_idle_complete(before) {return {.Refused, .Status}}
	drift := generation_idle_difference(baseline, &before.physical)
	if !generation_recovery_needed(g, drift) {return {.Refused, .Recovery_Needed}}
	if review == nil || !generation_idle_pin_valid(recovered) {return {.Refused, .Status}}
	receipt := &recovered.status.receipt
	if generation_review_fault(review, receipt) != .None {return {.Refused, .Recovery_Review}}
	if !generation_idle_complete(after) {return {.Refused, .Status}}
	if after.physical.status.receipt != receipt^ {return {.Refused, .Recovery_Review}}
	fault := generation_idle_difference(recovered, &after.physical)
	if fault != .None {return {.Refused, fault}}
	return generation_reconciled_locked(g, drift)
}

@(private = "file")
generation_delivery_decision :: proc(fault: Generation_Fault) -> Generation_Result {
	if fault != .None {return {.Refused, fault}}
	return {.Accepted, .None}
}

// Status-only delivery for callers that supply the retained and observed
// installer status. The owner still serializes and performs the operation.
generation_delivery :: proc(g: ^Generation_Guard, baseline, observed: ^Generation_Status) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	fault := generation_release_veto(g)
	if fault == .None {fault = generation_status_fault(baseline, observed, false)}
	return generation_delivery_decision(fault)
}

// Status-only recovery. A fenced join itself establishes the need for
// recovery. Otherwise the before status must independently show divergence.
generation_reconcile :: proc(g: ^Generation_Guard, baseline, before, after: ^Generation_Status,
	review: ^Generation_Review, incumbent: Generation_Incumbent_Exit = {}) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	veto := generation_reconcile_veto(g, incumbent)
	if veto != .None {return {.Refused, veto}}
	drift := generation_status_fault(baseline, before, false)
	if !generation_recovery_needed(g, drift) {return {.Refused, .Recovery_Needed}}
	if generation_review_fault(review, &after.receipt) != .None {return {.Refused, .Recovery_Review}}
	fault := generation_status_fault(after, after, false)
	if fault != .None {return {.Refused, fault}}
	return generation_reconciled_locked(g, drift)
}
