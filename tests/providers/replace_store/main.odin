#+build darwin
package main

// External consumer of the production replacement API. The transcript gives
// each invocation an already initialized, private fixture and reopens it via
// the shipped executable. The only fault seam is the existing commit hook.

import "core:fmt"
import "core:os"
import pv "../../../odin/providers"
import ps "../../../odin/providers/store"
import lc "../../../odin/localconfig"

run :: proc() -> bool {
	args := os.args
	if len(args) != 5 {return false}
	loc, locator_reason := lc.resolve(args[2], args[3])
	if locator_reason != .None {return false}
	revision, valid := pv.parse_revision(args[4])
	if !valid {return false}
	models := [?]string{"fault-b", "fault-a", "fault-b"}
	request := pv.Replacement{
		id = "typed",
		grant = {namespace = "local", id = "typed", rights = {.Add, .Remove}},
		expected = revision,
		driver = .OpenRouter,
		env = "NOKO_FIXTURE_KEY",
		custom = models[:],
	}
	want := pv.Reason.Forbidden
	switch args[1] {
	case "no-grant": request.grant.rights = {}
	case "add-only": request.grant.rights = {.Add}
	case "remove-only": request.grant.rights = {.Remove}
	case "update-only": request.grant.rights = {.Update}
	case "wrong-id": request.grant.id = "sibling"
	case "wrong-actor": request.grant.namespace = "other"
	case "before":
		when ps.FAULTS {ps.inject_fault(.Before_Commit)} else {return false}
		want = .IO
	case "after":
		when ps.FAULTS {ps.inject_fault(.After_Commit)} else {return false}
		want = .Uncertain
	case: return false
	}
	snapshot, err := new(pv.Snapshot)
	if err != nil {return false}
	defer free(snapshot)
	snapshot.revision = 1 // A refusal must clear the output even if reused.
	reason := ps.replace(&loc, "local", &request, snapshot)
	fmt.println(pv.reason_text(reason))
	return reason == want && snapshot^ == (pv.Snapshot{})
}

main :: proc() {
	if !run() {os.exit(1)}
}
