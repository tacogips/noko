#+test
package eventsserve

import "core:testing"

@(test)
redispatch_argv :: proc(t: ^testing.T) {
	parsed, fault := parse_args({"--redispatch=legacy", "emit", "hook", "--scope=project", "--retry-key=Case_1.2-3"})
	testing.expect_value(t, fault.reason, "")
	testing.expect_value(t, parsed.redispatch, "legacy")
	testing.expect_value(t, parsed.retry_key, "Case_1.2-3")
	for args in ([][]string{
		{"emit", "hook", "--redispatch", "id", "--retry-key", "k"},
		{"emit", "hook", "--redispatch", "id", "--scope", "all", "--retry-key", "k"},
		{"emit", "", "--redispatch", "id", "--scope", "project", "--retry-key", "k"},
		{"serve", "--redispatch", "id", "--scope", "project", "--retry-key", "k"},
		{"--read-only", "emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "k"},
		{"emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "k", "--status", "failed"},
		{"emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "k", "--mock-scenario", "file"},
		{"emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "k", "--limit", "1"},
		{"emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "k", "--retry-key", "j"},
		{"emit", "hook", "--redispatch", "id", "--scope", "project", "--retry-key", "é"},
	}) {
		_, bad := parse_args(args)
		testing.expect(t, bad.reason != "")
	}
	help, inert := parse_args({"emit", "--help", "--redispatch", "id"})
	testing.expect(t, help.help && inert.reason == "")
}

@(test)
redispatch_exact_correction :: proc(t: ^testing.T) {
	data := `{"agent_access":"read-only","event_id":"e","rule_id":"r","receipt_id":"legacy\u002d1","envelope":{"source_id":"hook","event_id":"e","occurred_at":1,"payload":{}},"outcome":{"kind":"dispatched","session_id":"1"}}
{"agent_access":"none","event_id":"e","rule_id":"r","receipt_id":"legacy-1","envelope":{"source_id":"hook","event_id":"e","occurred_at":1,"payload":{}},"outcome":{"kind":"failed","reason":"agent run was not recorded"}}`
	rows, ok := parse_log(transmute([]u8)data, context.allocator)
	defer log_destroy(&rows, context.allocator)
	if !testing.expect(t, ok) do return
	i, selected := select_original(rows[:], "legacy-1", "hook")
	testing.expect_value(t, selected, Original_Status.Eligible)
	testing.expect_value(t, i, 1)
	_, mismatch := select_original(rows[:], "legacy-1", "other")
	testing.expect_value(t, mismatch, Original_Status.Conflict)
	reversed := [2]Receipt{rows[1], rows[0]}
	_, reversal := select_original(reversed[:], "legacy-1", "hook")
	testing.expect_value(t, reversal, Original_Status.Conflict)
	alias := [3]Receipt{rows[0], rows[1], rows[1]}
	alias[2].receipt_id = "another-ordinary-id"
	_, ambiguous := select_original(alias[:], "legacy-1", "hook")
	testing.expect_value(t, ambiguous, Original_Status.Conflict)
	broken := [2]Receipt{rows[0], rows[1]}
	broken[0].envelope_matches = false
	_, inner := select_original(broken[:], "legacy-1", "hook")
	testing.expect_value(t, inner, Original_Status.Conflict)
}

@(test)
redispatch_lineage_round_trip :: proc(t: ^testing.T) {
	a := context.allocator
	request := digest_fields({"test"})
	id, hex := redispatch_id(&request), digest_text(request)
	parent := Receipt{receipt_id = "escaped\"original", source_id = "hook", event_id = "e", rule_id = "r",
	                  envelope = `{"event_id":"e","occurred_at":1,"payload":{},"source_id":"hook"}`,
	                  outcome = .Dispatched, detail = "local-run", agent_access = .None}
	child := parent
	child.original_receipt_id, child.request_digest, child.receipt_id = parent.receipt_id, string(hex[:]), string(id[:])
	line := writer(a)
	defer delete(line.bytes)
	render_receipt(&line, parent)
	put(&line, "\n")
	render_receipt(&line, child)
	rows, ok := parse_log(line.bytes[:], a)
	defer log_destroy(&rows, a)
	if !testing.expect_value(t, ok, true) do return
	testing.expect_value(t, len(rows), 2)
	testing.expect_value(t, rows[1].original_receipt_id, parent.receipt_id)
	testing.expect_value(t, rows[1].request_digest, child.request_digest)
	_, selected := select_original(rows[:], child.receipt_id, "hook")
	testing.expect_value(t, selected, Original_Status.Conflict)
	put(&line, "\n")
	render_receipt(&line, child)
	rejected, duplicate := parse_log(line.bytes[:], a)
	defer log_destroy(&rejected, a)
	testing.expect_value(t, duplicate, false)
	clear(&line.bytes)
	render_receipt(&line, child)
	orphan, accepted := parse_log(line.bytes[:], a)
	defer log_destroy(&orphan, a)
	testing.expect_value(t, accepted, false)
}
