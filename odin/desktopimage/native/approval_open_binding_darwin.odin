#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:crypto/sha2"
import "core:strings"

@(private)
Open_Original :: struct {
	channel, child: dd.ID,
	argv: []string,
	argv_digest, policy_pin: dd.Digest,
	grant: Engine_Grant,
	request_bytes, policy_bytes: string,
	stage: dd.Bundle,
	produced: Approval_Produced,
	verified: Approval_Verified,
	approval: Engine_Approval,
}

// Call after the host confirms the live peer and supplies the independent
// original. Returned strings borrow immutable payload bytes. Keep those bytes
// live through final use and place the projection at its final address before
// approval_source_expected borrows its argument slots.
@(private)
project_open2 :: proc(payload: string, actual: []string, dry_present: bool,
                      original: ^Open_Original) -> (Approval_Projection, dd.Error) {
	if original == nil do return {}, .Invalid
	if len(actual) != 8 && len(actual) != 6 do return {}, .Invalid
	for word in actual {
		if word == "" || strings.index_byte(word, 0) >= 0 do return {}, .Invalid
	}
	command, parsed := di.parse_image_command(actual[1:])
	if !parsed do return {}, .Invalid
	decision := di.decide_image_command(command, dry_present)
	if decision != .Read_Authority do return {}, .Authority

	if len(actual) != len(original.argv) do return {}, .Pin
	for word, i in actual {
		if word != original.argv[i] do return {}, .Pin
	}
	// Delivery hashes each argument after argv[0] followed by one NUL.
	hash: sha2.Context_256
	sha2.init_256(&hash)
	separator: [1]u8
	for word in actual[1:] {
		sha2.update(&hash, transmute([]u8)word)
		sha2.update(&hash, separator[:])
	}
	digest: dd.Digest
	sha2.final(&hash, digest[:])
	if digest != original.argv_digest do return {}, .Pin

	open, err := approval_profile2_decode(Approval_Profile2_Open, payload)
	if err != .None do return {}, err
	if open.argv != digest do return {}, .Pin
	if open.channel != original.channel || open.child != original.child ||
	   open.grant.operation != original.grant.operation || open.grant.caller != original.grant.caller {
		return {}, .Authority
	}
	if open.grant.request != original.grant.request || open.grant.policy != original.grant.policy ||
	   open.grant.manifest != original.grant.manifest {
		return {}, .Pin
	}
	if open.grant != original.grant do return {}, .Authority
	if open.request_bytes != original.request_bytes || open.policy_bytes != original.policy_bytes {
		return {}, .Pin
	}

	switch open.grant.operation {
	case .Produce:
		if original.produced != {} || original.verified != {} || original.approval != {} do return {}, .Record
	case .Verify:
		if original.verified != {} || original.approval != {} do return {}, .Record
		if open.produced != original.produced do return {}, .Pin
	case .Handoff:
		nested := Approval_Produced{open.verified.record.produced, open.verified.produced_stamps}
		if open.verified != original.verified || open.approval != original.approval ||
		   nested != original.produced {
			return {}, .Pin
		}
	case .Invalid:
		return {}, .Authority
	}

	// These are read-only views, as in approval_profile2_fields.
	legacy := Approval_Open{
		open.channel, open.child, open.argv, open.grant,
		transmute([]u8)open.request_bytes, transmute([]u8)open.policy_bytes,
		open.produced, open.verified, open.approval,
	}
	projected, project_error := approval_project(&legacy, dd.Digest(command.request), original.policy_pin,
	                                             &original.stage, command, decision)
	if project_error != .None do return {}, project_error
	if !approval_stage_matches(&projected.stage, &original.stage) do return {}, .Pin
	return projected, .None
}
