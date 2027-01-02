#+build darwin
package imagenative

import dd "../../desktopdelivery"
import di ".."

@(private)
terminal2_set_contains :: proc(s: Engine_Set, id: dd.Root_ID) -> bool {
	return id == s.parent || id == s.root || id == s.image.id || id == s.checksum.id ||
	       id == s.manifest.id || id == s.casks_dir || id == s.cask.id
}

@(private = "file")
terminal2_snapshot_stamps :: proc(s: ^Held_Set_Evidence) -> [6]Approval_Stamp {
	stamps := [6]Held_Metadata_Stamp{
		s.root.creation.stamp, s.image.local_pin.provenance, s.checksum.local_pin.provenance,
		s.manifest.local_pin.provenance, s.casks.creation.stamp, s.cask.local_pin.provenance,
	}
	result: [6]Approval_Stamp
	for stamp, i in stamps do result[i] = {stamp.tag, stamp.digest}
	return result
}

@(private)
terminal2_production_matches :: proc(r: ^Approval_Result, p: ^Approval_Terminal2_Production) -> bool {
	s := &p.candidate.evidence
	produced := &r.produced.record
	stamps := terminal2_snapshot_stamps(s)
	work := p.parents.deltas[1].subject.identity.id
	if p.candidate.origin.grant != produced.grant || p.candidate.origin.step != .Candidate_Close ||
	   s.material.expected != produced.set || s.parent_stat != p.parents.final ||
	   s.root.creation != p.parents.deltas[0].subject || terminal2_set_contains(produced.set, work) ||
	   ([4]Approval_Stamp{stamps[0], stamps[1], stamps[2], stamps[3]}) != r.produced.stamps {
		return false
	}
	final := &s.image.local_pin
	ids := [5]dd.ID{r.submissions[0].dispatch.invocation, r.submissions[1].dispatch.invocation,
	                 p.images[0].invocation, p.images[1].invocation, p.images[2].invocation}
	for id, i in ids {
		for prior in ids[:i] {
			if prior == id do return false
		}
	}

	effects := [3]di.Effect{.Create_Dmg, .Sign_Dmg, .Dmg_Staple}
	for &revision, i in p.images {
		f := &revision.pin
		if revision.effect != effects[i] || f.binding != final.binding || f.leaf != final.leaf ||
		   f.stamp.uid != s.material.uid || f.id == work {
			return false
		}
		for &prior in p.images[:i] {
			if prior.pin.content.digest == f.content.digest do return false
		}
		// The immediately preceding inode is still held. The same inode
		// therefore implies an in-place revision with unchanged identity.
		if i > 0 {
			prior := &p.images[i-1].pin.stamp
			if f.id == prior.id {
				stable := f.stamp
				stable.length, stable.modified, stable.changed = prior.length, prior.modified, prior.changed
				if stable != prior^ do return false
			}
		}
	}
	signed := p.images[1].pin.content
	return (di.Image_Measurement{signed.length, signed.digest}) == r.submissions[1].dispatch.input &&
	       p.images[2].pin == final^
}

@(private)
terminal2_transfer_matches :: proc(m: ^Approval_Moved, p: ^Approval_Terminal2_Transfer) -> bool {
	before := &p.sealed.evidence
	after := &p.durable.evidence
	move := &p.parents.deltas[3]
	work := p.parents.deltas[1].subject.identity.id
	set := m.record.set
	// Work is removed before Casks and its file are created. Only compare
	// against nodes that coexist with work.
	copy_set := set
	copy_set.cask, copy_set.casks_dir = {}, {}
	if p.sealed.origin != (Engine_Boundary{m.record.grant, .Seal_Set}) ||
	   p.durable.origin != (Engine_Boundary{m.record.grant, .Durable_Reopen}) ||
	   before.material.expected != set || after.material.expected != set ||
	   before.parent_stat != move.before || after.parent_stat != move.after || move.after != p.parents.final ||
	   before.root.creation != move.subject || after.root.creation != move.subject ||
	   terminal2_set_contains(copy_set, work) || terminal2_set_contains(m.record.verified.set, work) ||
	   terminal2_snapshot_stamps(after) != m.stamps {
		return false
	}
	version := string(after.material.version[:after.material.version_len])
	if !approval_asset_matches(m.record.approval.binding.asset, version) do return false

	material := after.material
	material.at = .Sealed
	material.destination_len, material.destination = 0, {}
	root := after.root.stat
	root.changed = before.root.stat.changed
	return material == before.material && root == before.root.stat &&
	       before.image == after.image && before.checksum == after.checksum && before.manifest == after.manifest &&
	       before.casks == after.casks && before.cask == after.cask
}

// Optional comparisons against values already obtained independently by the
// caller. These are borrowed projections, with no registration lookup or
// authority. An unavailable projection is represented by nil.
@(private)
Approval_Terminal2_Expected :: struct {
	grant, producer_grant, verifier_grant: ^Engine_Grant,
	issue_parent: ^Held_File_Stamp,
	produced: ^Approval_Produced,
	verified: ^Approval_Verified,
	submissions: [2]^Approval_Submission_Slot,
}

// Validate the value and check independent projections. An
// Incomplete call carries no grant or Parents. Check its header nonce and
// compare only the submission facts actually present.
@(private)
approval_terminal2_matches :: proc(value: ^Approval_Terminal2, expected: ^Approval_Terminal2_Expected) -> bool {
	if expected == nil do return false
	if _, err := encode_terminal2(nil, value); err != .None do return false
	r := &value.call.result
	if expected.grant != nil && value.call.nonce != expected.grant.nonce do return false

	for slot, i in r.submissions {
		if independent := expected.submissions[i]; independent != nil {
			if (slot.dispatch != {} && slot.dispatch != independent.dispatch) ||
			   (slot.diagnostic_id != {} && slot.diagnostic_id != independent.diagnostic_id) ||
			   (slot.accepted != {} && slot.accepted != independent.accepted) {
				return false
			}
		}
	}
	if r.completion == .Incomplete do return true

	grant: Engine_Grant
	parent: Held_File_Stamp
	produced: Approval_Produced
	verified: Approval_Verified
	switch &arm in value.evidence {
	case Approval_Terminal2_Production:
		grant, parent = r.produced.record.grant, arm.parents.initial
		produced = r.produced
	case Approval_Terminal2_Verification:
		grant, parent = r.verified.record.grant, arm.parents.initial
		verified = r.verified
		produced = {verified.record.produced, verified.produced_stamps}
	case Approval_Terminal2_Transfer:
		grant, parent = r.moved.record.grant, arm.parents.initial
		verified = {r.moved.record.verified, r.moved.produced_stamps}
		produced = {verified.record.produced, verified.produced_stamps}
	case Approval_Terminal2_Incomplete:
		return false
	}
	return grant != {} &&
	       (expected.grant == nil || grant == expected.grant^) &&
	       (expected.issue_parent == nil || parent == expected.issue_parent^) &&
	       (expected.producer_grant == nil || produced.record.grant == expected.producer_grant^) &&
	       (expected.verifier_grant == nil || verified.record.grant == expected.verifier_grant^) &&
	       (expected.produced == nil || produced == expected.produced^) &&
	       (expected.verified == nil || verified == expected.verified^)
}
