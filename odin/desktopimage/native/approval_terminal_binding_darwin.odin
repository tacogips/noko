#+build darwin

package imagenative

import dd "../../desktopdelivery"

// Compare the child Terminal with its frozen call (including the original
// review for Handoff) and observations. All inputs are immutable call borrows.
@(private)
compare_terminal2 :: proc(payload: []u8, expected: ^Approval_Terminal2_Expected,
                          header: ^Approval_Call, evidence: ^Approval_Terminal2_Evidence) -> dd.Error {
	if expected == nil || header == nil || evidence == nil do return .Invalid
	if expected.grant == nil || expected.submissions[0] == nil || expected.submissions[1] == nil {
		return .Invalid
	}
	value, err := decode_terminal2(payload)
	if err != .None do return err
	if _, grant_err := approval_encode(nil, expected.grant^); grant_err != .None do return grant_err
	if _, header_err := approval_encode(nil, header^); header_err != .None do return header_err

	call := &value.call
	if header.opcode != .Terminal || call.channel != header.channel || call.child != header.child ||
	   call.nonce != header.nonce || call.nonce != expected.grant.nonce ||
	   call.sequence != header.sequence || call.effect != header.effect ||
	   call.result.completion != header.result.completion {
		return .Authority
	}

	operation: Engine_Operation
	arm_matches: bool
	switch call.result.completion {
	case .Incomplete:
		_, arm_matches = evidence^.(Approval_Terminal2_Incomplete)
	case .Candidate_Closed:
		operation = .Produce
		_, arm_matches = evidence^.(Approval_Terminal2_Production)
	case .Observations_Complete:
		operation = .Verify
		_, arm_matches = evidence^.(Approval_Terminal2_Verification)
	case .Handoff_Complete:
		operation = .Handoff
		_, arm_matches = evidence^.(Approval_Terminal2_Transfer)
	case .Help_Written:
		return .Record
	}
	if !arm_matches do return .Record
	if operation != .Invalid {
		if expected.grant.operation != operation do return .Authority
		if expected.issue_parent == nil || expected.producer_grant == nil || expected.produced == nil ||
		   (operation != .Produce && (expected.verifier_grant == nil || expected.verified == nil)) {
			return .Invalid
		}
	}
	if !approval_terminal2_matches(&value, expected) do return .Pin

	// The projection helper compares only the facts present on the wire.
	// The child has both complete slots, including independently observed zeros.
	for slot, i in call.result.submissions {
		if slot != expected.submissions[i]^ do return .Pin
	}
	if call^ != header^ || value.evidence != evidence^ do return .Pin
	return .None
}
