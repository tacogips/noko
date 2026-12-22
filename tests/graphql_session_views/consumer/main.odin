#+build darwin
package main

// External consumer of the public session view decisions and reader. It
// imports the packages as an outside caller would and checks the boundary
// vectors of the design. The reader is called only on a path that does not
// exist, so it must answer a typed refusal and a zero view.

import "core:fmt"
import "core:os"
import runhost "../../../odin/runhost"
import sv "../../../odin/sessionview"

failures := 0

expect :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s", what)
	}
}

main :: proc() {
	for g in ([?]sv.Grant{.Family, .Result, .Progress}) {
		full := sv.Query_Ctx{true, true, true, true, sv.grant_field(g)}
		expect(sv.admit(g, full), "granted field admitted")
		expect(!sv.admit(g, {false, true, true, true, sv.grant_field(g)}), "foreign principal denied")
		expect(!sv.admit(g, {true, false, true, true, sv.grant_field(g)}), "changed tuple denied")
		expect(!sv.admit(g, {true, true, false, true, sv.grant_field(g)}), "mutation denied")
		expect(!sv.admit(g, {true, true, true, false, sv.grant_field(g)}), "arguments denied")
		expect(!sv.admit(g, {true, true, true, true, "sessionStatus"}), "other field denied")
	}
	expect(!sv.admit(.None, {true, true, true, true, ""}), "no grant denies everything")
	expect(sv.may_read(true, 0) && !sv.may_read(true, 1) && !sv.may_read(false, 0), "single read")
	expect(sv.publication(true, .Ok, true, 1) == .View, "view after a confirmed read")
	expect(sv.publication(true, .Stale, true, 1) == .Refusal, "refusal carries only the code")
	expect(sv.publication(true, .Ok, false, 1) == .None, "no view unprojected")
	expect(sv.publication(false, .Ok, true, 1) == .None, "no view after failed settlement")
	expect(sv.publication(true, .Ok, true, 2) == .None, "no view after a second read")
	expect(sv.publication(true, .Ok, true, 0) == .None, "no view without a read")
	expect(sv.result_status("") == "pending" && sv.result_status("succeeded") == "succeeded" && sv.result_status("cancelled") == "failed", "result status")
	// Every store reason maps to one typed code at the check that detects it.
	expect(runhost.view_code(.None) == .Ok, "none is ok")
	expect(runhost.view_code(.Missing) == .Missing && runhost.view_code(.Incomplete) == .Missing && runhost.view_code(.Missing_Result) == .Missing, "missing reasons")
	expect(runhost.view_code(.Corrupt) == .Corrupt && runhost.view_code(.Bad_Result) == .Corrupt, "corrupt reasons")
	expect(runhost.view_code(.Identity_Mismatch) == .Mixed, "identity conflict is mixed")
	expect(runhost.view_code(.Stale) == .Stale, "stale")
	expect(runhost.view_code(.Policy) == .Policy && runhost.view_code(.Unsupported) == .Unsupported && runhost.view_code(.Limit) == .Limit, "policy, unsupported and limit")
	expect(runhost.view_code(.IO) == .IO && runhost.view_code(.Busy) == .IO && runhost.view_code(.Invalid) == .IO, "other reads are io")

	// The public reader against a store that does not exist, for each grant and
	// for the zero and maximum run ids.
	for g in ([?]sv.Grant{.Family, .Result, .Progress}) {
		for id in ([?]u64{1, max(u64)}) {
			view, code := runhost.session_view_read("/nonexistent-session-views-root", id, g)
			expect(code != .Ok, "a missing store is never confirmed")
			expect(view == (runhost.Session_View{}), "a refused read returns a zero view")
		}
		view, code := runhost.session_view_read("/nonexistent-session-views-root", 0, g)
		expect(code != .Ok && view == (runhost.Session_View{}), "run zero is refused")
	}
	view, code := runhost.session_view_read("/nonexistent-session-views-root", 1, .None)
	expect(code == .Policy && view == (runhost.Session_View{}), "no grant is refused")
	if failures != 0 { os.exit(1) }
	fmt.println("graphql-session-views consumer ok")
}
