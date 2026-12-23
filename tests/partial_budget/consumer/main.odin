package main

// Importing consumer of the production RC5 entries over one private directory
// of synthetic bytes. usage: consumer ABSOLUTE_PRIVATE_ROOT

import "core:fmt"
import "core:os"
import rh "../../../odin/runhost"

failures := 0

check :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.println("FAIL:", what)
	}
}

main :: proc() {
	if len(os.args) != 2 {
		os.exit(2)
	}
	root := os.args[1]
	payload := [8]u8{'s', 'y', 'n', 't', 'h', 'e', 't', 'c'}
	req := rh.Partial_Request{
		run_id = 1, step_id = 1, operation = 1, route = rh.PARTIAL_ROUTE_LOCAL_PARTS,
		policy_revision = 1, limit = 2, budget_ms = 30_000, parent_remaining_ms = 30_000,
		backoff_ms = 500, payload = payload[:],
	}
	first := rh.partial_budget_run(root, req)
	check(first.status == .Accepted && first.calls == 1 && first.spent == 1, "normal execution")
	duplicate := rh.partial_budget_run(root, req)
	check(duplicate.status == .Duplicate && duplicate.calls == 0, "duplicate delivery")
	reopened := rh.partial_budget_resume(root, req)
	check(reopened.status == .Accepted && reopened.calls == 0 && reopened.spent == 1, "reopen")
	changed := req
	changed.policy_revision = 2
	check(rh.partial_budget_resume(root, changed).status == .Mismatch, "changed binding")
	changed = req
	changed.route = 2
	changed.operation = 2
	check(rh.partial_budget_run(root, changed).status == .Invalid, "unlisted route")
	check(rh.partial_budget_resume(root, changed).status == .Invalid, "unlisted route resume")
	fmt.printfln("partial-budget consumer failures=%d", failures)
	os.exit(failures == 0 ? 0 : 1)
}
