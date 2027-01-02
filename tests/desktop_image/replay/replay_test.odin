#+test
package main

import "core:bytes"
import "core:mem"
import "core:strings"
import "core:testing"
import q "../../../vendor/raven/quint-odin"

// Fixed wire inputs and independently written states. Row 2 refuses a foreign
// grant and retains the active state; row 3 consumes the original request.
IDLE :: `"phase":"idle","attempt":{"#bigint":"0"},"progress":{"count":{"#bigint":"0"},
"last":{"#bigint":"0"},"stoppedAt":{"#bigint":"0"},"cut":{"#bigint":"0"},"custody":false,"consumed":{"#bigint":"0"}}`

ACTIVE :: `"phase":"active","attempt":{"#bigint":"1"},"progress":{"count":{"#bigint":"0"},
"last":{"#bigint":"0"},"stoppedAt":{"#bigint":"0"},"cut":{"#bigint":"0"},"custody":true,"consumed":{"#bigint":"0"}}`

AFTER_GRANT :: `"phase":"active","attempt":{"#bigint":"1"},"progress":{"count":{"#bigint":"1"},
"last":{"#bigint":"1"},"stoppedAt":{"#bigint":"0"},"cut":{"#bigint":"0"},"custody":true,"consumed":{"#bigint":"1"}}`

COMMON :: `"content":{"app":{"#bigint":"0"},"frozen":{"#bigint":"0"},"zip":{"#bigint":"0"},
"image":{"#bigint":"0"},"measured":{"#bigint":"0"},"checksumRevision":{"#bigint":"0"},
"caskRevision":{"#bigint":"0"},"manifestAttempt":{"#bigint":"0"},"manifestRevision":{"#bigint":"0"}},
"appResult":{"id":{"#bigint":"0"},"submitted":{"#bigint":"0"},"validated":false},
"dmgResult":{"id":{"#bigint":"0"},"submitted":{"#bigint":"0"},"validated":false},
"mounted":{"status":"none","observed":{"#bigint":"0"},"detaches":{"#bigint":"0"}},
"publication":{"destination":"absent","moves":{"#bigint":"0"},"approvedAttempt":{"#bigint":"0"},
"approvedDestination":{"#bigint":"0"},"receiptAttempt":{"#bigint":"0"}},"cleanup":"none",
"reconciliation":{"submission":{"#bigint":"0"},"id":{"#bigint":"0"},"drift":{"#bigint":"0"}},
"origStage":{"#bigint":"4"},"origInstall":{"#bigint":"1"}`

TRACE_PREFIX :: `{"#meta":{"format":"ITF","status":"ok"},
"vars":["input","op","reply","requested","s"],"states":[`

ROW_INIT :: `{"#meta":{"index":0},"op":"init","reply":"ready","requested":{"#bigint":"0"},
"input":{"attempt":{"#bigint":"0"},"effect":{"#bigint":"0"},"outcome":"none",
"observed":{"#bigint":"0"},"binding":{"#bigint":"0"},"explicitKeychain":false},"s":{` + IDLE + "," + COMMON + "}}"

ROW_BEGIN :: `{"#meta":{"index":1},"op":"begin","reply":"started","requested":{"#bigint":"1"},
"input":{"attempt":{"#bigint":"1"},"effect":{"#bigint":"0"},"outcome":"none",
"observed":{"#bigint":"0"},"binding":{"#bigint":"0"},"explicitKeychain":false},"s":{` + ACTIVE + "," + COMMON + "}}"

ROW_REFUSED :: `{"#meta":{"index":2},"op":"complete","reply":"refused","requested":{"#bigint":"1"},
"input":{"attempt":{"#bigint":"2"},"effect":{"#bigint":"1"},"outcome":"clean",
"observed":{"#bigint":"1"},"binding":{"#bigint":"12"},"explicitKeychain":false},"s":{` + ACTIVE + "," + COMMON + "}}"

ROW_ACCEPTED :: `{"#meta":{"index":3},"op":"complete","reply":"accepted","requested":{"#bigint":"2"},
"input":{"attempt":{"#bigint":"1"},"effect":{"#bigint":"1"},"outcome":"clean",
"observed":{"#bigint":"1"},"binding":{"#bigint":"12"},"explicitKeychain":false},"s":{` + AFTER_GRANT + "," + COMMON + "}}"

FIXTURE :: TRACE_PREFIX + ROW_INIT + "," + ROW_BEGIN + "," + ROW_REFUSED + "," + ROW_ACCEPTED + "]}"

replay_text :: proc(text: string, rows: int) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	// Give each parse its own writable input and keep the source immutable.
	source, clone_err := bytes.clone_safe(transmute([]byte)text, allocator)
	if clone_err != nil do return 2
	root, err := q.json_parse(source, allocator)
	if err != nil do return 2
	return replay(root, rows, "test trace")
}

@(test)
complete_trace_includes_initial_refusal_and_successor :: proc(t: ^testing.T) {
	testing.expect_value(t, replay_text(FIXTURE, 4), 0)
	testing.expect_value(t, replay_text(FIXTURE, 3), 2) // Extra row.
	testing.expect_value(t, replay_text(FIXTURE, 5), 2) // Missing tail.
}

@(test)
every_coordinate_detects_divergence :: proc(t: ^testing.T) {
	Change :: struct { before, after: string }
	for change in ([?]Change{
		{`"op":"init"`, `"op":"observe"`},
		{`"reply":"ready"`, `"reply":"observed"`},
		{`"observed":{"#bigint":"0"},"binding":{"#bigint":"0"}`, `"observed":{"#bigint":"3"},"binding":{"#bigint":"0"}`},
		{`"origStage":{"#bigint":"4"}`, `"origStage":{"#bigint":"0"}`},
		{`"requested":{"#bigint":"2"}`, `"requested":{"#bigint":"3"}`},
		{`"reply":"refused"`, `"reply":"accepted"`},
		{`"last":{"#bigint":"1"}`, `"last":{"#bigint":"2"}`},
	}) {
		bad, replaced := strings.replace_all(FIXTURE, change.before, change.after, context.temp_allocator)
		testing.expect(t, replaced)
		testing.expectf(t, replay_text(bad, 4) == 1, "comparison for %s", change.before)
	}
}

@(test)
strict_itf_rejects_extra_duplicate_missing_and_mistyped_fields :: proc(t: ^testing.T) {
	Change :: struct { before, after: string }
	for change in ([?]Change{
		{`"format":"ITF"`, `"format":"ITF","format":"ITF"`},
		{`"vars":[`, `"extra":false,"vars":[`},
		{`["input","op"`, `["op","input"`},
		{`"index":2`, `"index":1`},
		{`"index":2`, `"index":{"#bigint":"2"}`},
		{`"reply":"refused"`, `"reply":"refused","extra":0`},
		{`"observed":{"#bigint":"1"}`, `"typo":{"#bigint":"1"}`},
		{`"effect":{"#bigint":"1"}`, `"effect":1`},
		{`"effect":{"#bigint":"1"}`, `"effect":{"#bigint":"01"}`},
		{`"effect":{"#bigint":"1"}`, `"effect":{"#bigint":"63"}`},
		{`"effect":{"#bigint":"1"}`, `"effect":{"#bigint":"1","extra":0}`},
		{`"effect":{"#bigint":"1"}`, `"effect":{"#bigint":"1","#bigint":"1"}`},
		{`"explicitKeychain":false`, `"explicitKeychain":"false"`},
		{`,"validated":false`, ""},
		{`"validated":false`, `"validated":false,"validated":true`},
		{`"status":"none"`, `"status":"closed"`},
		{`"op":"begin"`, `"op":"init"`},
		{`"op":"begin"`, `"op":"observe"`}, // Observe has no attempt operand.
		{`"op":"complete"`, `"op":"tool"`},
		{`"outcome":"clean"`, `"outcome":"none"`}, // Invalid for complete.
		{`"detaches":{"#bigint":"0"}`, `"detaches":{"#bigint":"4"}`},
	}) {
		bad, replaced := strings.replace_all(FIXTURE, change.before, change.after, context.temp_allocator)
		testing.expect(t, replaced)
		testing.expectf(t, replay_text(bad, 4) == 2, "strict decode for %s", change.after)
	}
	testing.expect_value(t, replay_text(FIXTURE, 4), 0)
}
