package main

import "core:fmt"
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
ROW_FORMAT :: `{"#meta":{"index":%d},"op":"%s","reply":"%s","requested":{"#bigint":"%d"},
"input":{"attempt":{"#bigint":"%d"},"effect":{"#bigint":"%d"},"outcome":"%s",
"observed":{"#bigint":"%d"},"binding":{"#bigint":"%d"},"explicitKeychain":false},"s":{%s,%s}}`

fixture :: proc() -> string {
	return fmt.tprintf("%s%s,%s,%s,%s]}",
		TRACE_PREFIX,
		fmt.tprintf(ROW_FORMAT, 0, "init", "ready", 0, 0, 0, "none", 0, 0, IDLE, COMMON),
		fmt.tprintf(ROW_FORMAT, 1, "begin", "started", 1, 1, 0, "none", 0, 0, ACTIVE, COMMON),
		fmt.tprintf(ROW_FORMAT, 2, "complete", "refused", 1, 2, 1, "clean", 1, 12, ACTIVE, COMMON),
		fmt.tprintf(ROW_FORMAT, 3, "complete", "accepted", 2, 1, 1, "clean", 1, 12, AFTER_GRANT, COMMON),
	)
}

replay_text :: proc(text: string, rows: int) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	root, err := q.json_parse(transmute([]u8)text, mem.dynamic_arena_allocator(&arena))
	if err != nil do return 2
	return replay(root, rows, "test trace")
}

@(test)
complete_trace_includes_initial_refusal_and_successor :: proc(t: ^testing.T) {
	source := fixture()
	testing.expect_value(t, replay_text(source, 4), 0)
	testing.expect_value(t, replay_text(source, 3), 2) // Extra row.
	testing.expect_value(t, replay_text(source, 5), 2) // Missing tail.
}

@(test)
every_coordinate_detects_divergence :: proc(t: ^testing.T) {
	source := fixture()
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
		bad, replaced := strings.replace_all(source, change.before, change.after, context.temp_allocator)
		testing.expect(t, replaced)
		testing.expectf(t, replay_text(bad, 4) == 1, "comparison for %s", change.before)
	}
}

@(test)
strict_itf_rejects_extra_duplicate_missing_and_mistyped_fields :: proc(t: ^testing.T) {
	source := fixture()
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
		bad, replaced := strings.replace_all(source, change.before, change.after, context.temp_allocator)
		testing.expect(t, replaced)
		testing.expectf(t, replay_text(bad, 4) == 2, "strict decode for %s", change.after)
	}
}
