package main

// External consumer of the public surface the route is built from. Each value
// is what production returns for a fixed literal. No IO and no process.

import "core:os"
import fr "../../../odin/flowrun"
import host "../../../odin/runhost"
import rp "../../../odin/runprogress"
import st "../../../odin/runstore"

require :: proc(ok: bool, what: string) {
	if !ok {
		os.write_string(os.stderr, what)
		os.exit(1)
	}
}

main :: proc() {
	dst: [256]u8
	facts, assembled, measured := host.prompt_measure(.Local_Overflow, "ok", dst[:])
	require(measured && assembled == "[local handover: local overflow]\nok" && facts.frame_bytes == 116, "measure\n")

	grant := fr.Grant{executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
	commitment, committed := host.admission_grant_commitment(grant)
	require(committed && commitment != (st.Digest{}), "grant\n")

	decision := rp.admit_repair({}, {}, {}, {final_limit = 1})
	require(decision == rp.Repair_Decision{.Not_Rejected, 0}, "admission\n")

	turn, allowed := host.prompt_gate({
		acknowledged = true, owner_ok = true, granted = true, clock_ok = true, input_ok = true,
		start_ms = 1, now_ms = 1, deadline_ms = 2,
	})
	require(allowed && turn == 1, "gate\n")

	issue: host.Prompt_Issue
	route, resolved := host.prompt_route(grant, host.prompt_attempt_of({identity = {run_id = 1}, attempt = 1}, 1, 1), "ok", 1, turn, true)
	require(resolved && host.prompt_issue_begin(&issue, route, 1), "issue\n")
	require(!host.prompt_issue_begin(&issue, route, 1), "held reissue\n")
	host.prompt_issue_finish(&issue, {})
	require(!host.prompt_issue_begin(&issue, route, 1), "spent reissue\n")
	os.write_string(os.stdout, "consumer: ok\n")
}
