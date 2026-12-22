package runhost

// Pure typed response decisions shared by the durable path and its replay
// consumer (docs/migration/noko-plan-questions.md). Nothing here touches a
// file, a store or a provider, and nothing grants a launch.

import rs "../runstate"
import fr "../flowrun"
import "core:mem"

Response_Mode :: enum u8 {
	Refused,
	Strict,   // pinned typed admission
	Old_Wait, // the exact older local question, unpinned
}

Response_Decision :: struct {
	mode:               Response_Mode,
	question:           bool,
	revision, instance: [32]u8, // zero unless Strict
}

// Runs the create (.Invalid) or reopen admission of the real path and reports
// its decision. The code is the exact diagnostic text of that path.
response_decision :: proc(source: []u8, agent: bool, version: Policy_Version, a: mem.Allocator) -> (d: Response_Decision, code: string) {
	ad, qplan, c := admit_or_question(source, agent, a, version)
	if len(c) != 0 {
		return {}, c
	}
	defer admitted_release(&ad)
	defer question_release(&qplan)
	if qplan != nil {
		return {mode = .Old_Wait, question = true}, ""
	}
	return {
		mode = .Strict,
		question = plan_has_question(admitted_plan(&ad)),
		revision = ad.revision,
		instance = ad.instance,
	}, ""
}

// The public question ID and revision of the pending question of a head.
pending_question_id :: proc(head: ^rs.Workspace, plan: ^fr.Plan) -> (id: [QUESTION_ID_HEX_BYTES]u8, revision: u64, ok: bool) {
	q, pending := rs.pending_question(head, plan)
	if !pending {
		return {}, 0, false
	}
	return question_token(q.key, q.revision), q.revision, true
}

// Both the ID and the park revision must name the pending question of exactly
// this head. A spent, foreign or stale pair does not.
answer_names_question :: proc(head: ^rs.Workspace, plan: ^fr.Plan, supplied_id: string, if_revision: u64) -> bool {
	want, revision, pending := pending_question_id(head, plan)
	return pending && if_revision == revision && string(want[:]) == supplied_id
}
