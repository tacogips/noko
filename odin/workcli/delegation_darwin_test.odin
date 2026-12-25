#+test
#+build darwin
package workcli

import wb "../workboard"
import "core:testing"

@(test)
approve_command_refuses_with_fixed_text_and_without_a_store :: proc(t: ^testing.T) {
	out: Buffer
	defer buffer_release(&out)
	p := Approve_Args{id = "p", store = "/private/var/empty/noko-absent-root"}
	testing.expect_value(t, execute_approve(&p, &out), 1)
	testing.expect_value(t, string(out.data[:]), "outcome: rejected\nreason: proposal_not_found\n")
}

@(test)
every_proposal_error_has_one_closed_report :: proc(t: ^testing.T) {
	for err in wb.Proposal_Error {
		outcome, reason := proposal_refusal(err)
		testing.expect_value(t, outcome == .Ok, err == .None)
		testing.expect_value(t, reason == "", err == .None)
	}
}
