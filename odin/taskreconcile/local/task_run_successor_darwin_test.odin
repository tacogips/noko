#+test
#+build darwin
package reconcilestore

import "core:testing"
import tr ".."
import tc "../../taskcommand"

@(test)
run_successor_commitment_binds_framing_identity_and_deadline :: proc(t: ^testing.T) {
	proposal := Run_Successor_Proposal{
		source = {task = "ab", attempt = "c", session = "source", handover = "packet",
			report_body = "signed bytes", reservation_payload = "reservation bytes",
			decision_payload = "decision bytes", evidence_payload = "answer bytes", resume = "next",
			version = 4, fence = 2},
		destination = "new", attempt = "another", claim = "claim", issuer = "issuer", instance = "instance",
		nonce = "nonce", pid = 8, slot = 1, ticket = 5, ttl_nanos = 10_000_000_000,
		heartbeat_nanos = 1_000_000_000, issued = {100, 0}, expires = {110, 0},
	}
	expected := run_successor_commitment(&proposal)
	swapped := proposal
	swapped.source.task, swapped.source.attempt = "a", "bc"
	testing.expect(t, run_successor_commitment(&swapped) != expected)
	swapped = proposal
	swapped.source.evidence_payload = "different answer bytes"
	testing.expect(t, run_successor_commitment(&swapped) != expected)
	swapped = proposal
	swapped.ticket += 1
	testing.expect(t, run_successor_commitment(&swapped) != expected)
	swapped = proposal
	swapped.lease_digest[0] = 1
	testing.expect(t, run_successor_commitment(&swapped) != expected)
	swapped = proposal
	swapped.expires.seconds += 1
	testing.expect(t, run_successor_commitment(&swapped) != expected)
	testing.expect(t, !successor_deadline(&swapped, proposal.issued))
	testing.expect(t, successor_deadline(&proposal, proposal.issued))
	testing.expect(t, successor_deadline(&proposal, tr.Instant{109, 999_999_999}))
	testing.expect(t, !successor_deadline(&proposal, proposal.expires))
	testing.expect(t, !successor_deadline(&proposal, tr.Instant{99, 999_999_999}))
}

@(test)
run_successor_writer_refuses_missing_independent_gate :: proc(t: ^testing.T) {
	owner, failure, disposition := run_admit_successor("", {}, nil, {}, {})
	testing.expect_value(t, owner, Run_Owner{})
	testing.expect_value(t, failure, SUCCESSOR_GRANT_UNVERIFIED)
	testing.expect_value(t, disposition, tc.Admission_Disposition.Rolled_Back)
}
