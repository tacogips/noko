package main

// ITF replay of odin/graphmanagercli/graphmanagercli.qnt through the public
// production decision. Only the recorded inputs are applied. Route, verdict,
// effect count and consumed state come from production and are then compared.
//
// -define:GRAPHMANAGERCLI_MUTANT=stale_fence ignores the fence. The stale
// fence trace must then diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import gmc ".."

MUTANT :: #config(GRAPHMANAGERCLI_MUTANT, "")
#assert(MUTANT == "" || MUTANT == "stale_fence")

FIELDS := [?]string {
	"op", "spelled", "route", "issuedCall", "parsedOk", "storeBound", "runId", "fence", "confirmedRun",
	"confirmedFence", "outcome", "effects", "consumed",
}

WORDS := [?]string{gmc.WORD_SESSION, gmc.WORD_SEND, gmc.WORD_REPLAY, gmc.WORD_RETRY, gmc.WORD_RETRY_DELIVERY}
CALLS := [gmc.Action]string{.Session = "session", .Send = "send", .Replay = "replay", .Retry = "retry"}
VERDICTS := [gmc.Verdict]string {
	.Dispatch        = "dispatch",
	.Spent           = "spent",
	.Invalid         = "invalid",
	.Unbound         = "unbound",
	.Wrong_Execution = "wrongExecution",
	.Stale_Fence     = "staleFence",
}

Action :: struct {
	init:    bool,
	word:    string, // a member of WORDS, never trace bytes
	request: gmc.Request,
}

Expected :: struct {
	route, outcome: string,
	effects:        int,
	consumed:       bool,
}

State :: struct {
	gate:    gmc.Gate,
	route:   string,
	outcome: string,
	effects: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	word := q.expect_string(q.field_value(row, "spelled")) or_return
	call := q.expect_string(q.field_value(row, "issuedCall")) or_return
	switch op {
	case "init":    v.init = true
	case "attempt":
	case:           return v, fault("unknown op")
	}
	for known in WORDS {
		if known == word { v.word = known }
	}
	if v.word == "" { return v, fault("unknown word") }
	found := false
	for name, action in CALLS {
		if name == call { v.request.issued, found = action, true }
	}
	if !found { return v, fault("unknown call") }
	v.request.valid = q.expect_bool(q.field_value(row, "parsedOk")) or_return
	v.request.bound = q.expect_bool(q.field_value(row, "storeBound")) or_return
	v.request.run_id = q.expect_int(q.field_value(row, "runId"), u64) or_return
	v.request.fence = q.expect_int(q.field_value(row, "fence"), u64) or_return
	v.request.confirmed_run = q.expect_int(q.field_value(row, "confirmedRun"), u64) or_return
	v.request.confirmed_fence = q.expect_int(q.field_value(row, "confirmedFence"), u64) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	v.route = q.expect_string(q.field_value(row, "route")) or_return
	v.outcome = q.expect_string(q.field_value(row, "outcome")) or_return
	v.effects = q.expect_int(q.field_value(row, "effects"), int) or_return
	v.consumed = q.expect_bool(q.field_value(row, "consumed")) or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if !a.init { return false }
	s^ = {route = "session", outcome = "none"}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.init { return false }
	asked, known := gmc.action_of(a.word)
	if !known { return false }
	request := a.request
	request.asked = asked
	when MUTANT == "stale_fence" {
		request.fence = request.confirmed_fence
	}
	verdict := gmc.decide(&s.gate, request)
	if verdict == .Dispatch { s.effects += 1 }
	s.route = CALLS[asked]
	s.outcome = VERDICTS[verdict]
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "route", e.route, s.route)
	ok = q.check_field(diffs, "outcome", e.outcome, s.outcome) && ok
	ok = q.check_field(diffs, "effects", e.effects, s.effects) && ok
	return q.check_field(diffs, "consumed", e.consumed, s.gate.spent) && ok
}

cleanup :: proc(s: ^State) {
	s^ = {}
}

action_name :: proc(a: Action) -> string {
	return "init" if a.init else "attempt"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "graphmanagercli",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
