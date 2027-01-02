#+test
package loopops

import "core:mem"
import "core:strings"
import "core:testing"
import lv "../loopviews"

@(private = "file")
DEFINITION :: "0700000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
READY :: `{"loop":{"required":false,"evidence":{"required":true,"artifactRootPolicy":"runtime-owned"},` +
	`"gates":[{"id":"review","stepId":"judge"}],"implementationPlan":{"required":true,"pathPattern":"p/*.md"},` +
	`"policies":{"mutation":{"allowedWriteRoots":["src"],"scratchRoot":"tmp","commit":"deny","push":"deny"},` +
	`"process":{"nestedNoko":"deny","nestedCodex":"deny","allowedBackends":["miko"]}},` +
	`"notifications":{"channels":[{"type":"webhook"},{"type":"command"}]}}}`

@(private = "file")
arena_of :: proc(backing: []u8, arena: ^mem.Arena) -> mem.Allocator {
	mem.arena_init(arena, backing)
	return mem.arena_allocator(arena)
}

@(private = "file")
rendered :: proc(t: ^testing.T, text: string, a: mem.Allocator) -> (string, int) {
	meta, err := decode_loop(transmute([]u8)text, a)
	testing.expect_value(t, err, Decode_Error.None)
	report := evaluate_readiness(meta)
	out := strings.builder_make(a)
	if report.outcome == .Evaluated { render_readiness(&out, report) }
	return strings.to_string(out), readiness_exit(report)
}

@(test)
readiness_ready_keeps_warnings_advisory :: proc(t: ^testing.T) {
	backing := make([]u8, 8 << 20)
	defer delete(backing)
	arena: mem.Arena
	a := arena_of(backing, &arena)
	out, code := rendered(t, READY, a)
	testing.expect_value(t, code, EXIT_OK)
	testing.expect_value(t, out, `{"issues":[],"ready":true,"warnings":[{"code":"LOOP_NOTIFICATION_PORTABILITY",` +
		`"message":"command notification channels are not portable in packaged workflows; prefer webhook channels",` +
		`"path":"workflow.loop.notifications.channels[1]"}]}` + "\n")
}

@(test)
readiness_orders_issues_and_refuses_absent_loop :: proc(t: ^testing.T) {
	backing := make([]u8, 8 << 20)
	defer delete(backing)
	arena: mem.Arena
	a := arena_of(backing, &arena)
	meta, err := decode_loop(transmute([]u8)string(`{"loop":{"policies":{"mutation":{}}}}`), a)
	testing.expect_value(t, err, Decode_Error.None)
	report := evaluate_readiness(meta)
	want := [?]Check{.Evidence_Required, .Artifact_Root_Policy, .Gates, .Plan_Required, .Plan_Pattern,
		.Write_Roots, .Scratch_Root, .Commit, .Push, .Process}
	testing.expect_value(t, report.n, len(want))
	for check, i in want { testing.expect_value(t, report.issues[i], check) }
	testing.expect_value(t, readiness_exit(report), EXIT_REFUSED)
	for text in ([]string{`{}`, `{"loop":null}`}) {
		none, none_error := decode_loop(transmute([]u8)text, a)
		testing.expect_value(t, none_error, Decode_Error.None)
		testing.expect_value(t, evaluate_readiness(none).outcome, Readiness_Outcome.No_Loop_Metadata)
	}
}

@(test)
workflow_decoding_is_strict :: proc(t: ^testing.T) {
	backing := make([]u8, 8 << 20)
	defer delete(backing)
	arena: mem.Arena
	for text in ([]string{
		``, `{`, `{} x`, `{"a":1,}`, `{"loop":{},"loop":{}}`, `{"a":"\ud800"}`, `{"a":01}`, "{\"a\":\"\xff\"}",
	}) {
		a := arena_of(backing, &arena)
		_, err := decode_loop(transmute([]u8)text, a)
		testing.expectf(t, err == .Invalid_Json, "%q gave %v", text, err)
	}
	for text in ([]string{
		`[]`, `{"loop":[]}`, `{"loop":{"required":"yes"}}`, `{"loop":{"gates":{}}}`,
		`{"loop":{"policies":{"process":{"nestedRiela":"a","nestedNoko":"b"}}}}`,
		`{"loop":{"policies":{"mutation":{"allowedWriteRoots":[1]}}}}`,
	}) {
		a := arena_of(backing, &arena)
		_, err := decode_loop(transmute([]u8)text, a)
		testing.expectf(t, err == .Invalid_Type, "%q gave %v", text, err)
	}
	a := arena_of(backing, &arena)
	_, err := decode_loop(transmute([]u8)string(`{"s":"é\n\ud83d\ude00","n":-1.5e+3}`), a)
	testing.expect_value(t, err, Decode_Error.None)
}

@(test)
recovery_uses_exactly_one_selector :: proc(t: ^testing.T) {
	table := []Gate{{"review", "judge"}}
	step, reason := select_recovery(true, "mid", false, "", nil)
	testing.expect(t, step == "mid" && reason == .None)
	step, reason = select_recovery(false, "", true, "review", table)
	testing.expect(t, step == "judge" && reason == .None)
	_, reason = select_recovery(true, "mid", true, "review", table)
	testing.expect_value(t, reason, Selector_Reason.Conflicting_Selector)
	_, reason = select_recovery(false, "", false, "", table)
	testing.expect_value(t, reason, Selector_Reason.Missing_Selector)
	_, reason = select_recovery(false, "", true, "review", nil)
	testing.expect_value(t, reason, Selector_Reason.No_Gates)
	_, reason = select_recovery(false, "", true, "other", table)
	testing.expect_value(t, reason, Selector_Reason.Gate_Not_Found)
}

@(test)
gate_policy_refuses_incomplete_and_duplicate_entries :: proc(t: ^testing.T) {
	backing := make([]u8, 8 << 20)
	defer delete(backing)
	arena: mem.Arena
	cases := []struct {text: string, want: Decode_Error}{
		{`{}`, .No_Gates}, {`{"loop":{}}`, .No_Gates}, {`{"loop":{"gates":[]}}`, .No_Gates},
		{`{"loop":{"gates":[1]}}`, .Invalid_Type}, {`{"loop":{"gates":[{"id":1,"stepId":"a"}]}}`, .Invalid_Type},
		{`{"loop":{"gates":[{"id":"","stepId":"a"}]}}`, .Empty_Field},
		{`{"loop":{"gates":[{"id":"g"}]}}`, .Empty_Field},
		{`{"loop":{"gates":[{"id":"g","stepId":"a"},{"id":"g","stepId":"b"}]}}`, .Duplicate_Gate},
		{`{"loop":{"gates":[{"id":"g","stepId":"a"}]}}`, .None},
	}
	for c in cases {
		a := arena_of(backing, &arena)
		_, err := decode_gate_policy(transmute([]u8)c.text, a)
		testing.expectf(t, err == c.want, "%q gave %v", c.text, err)
	}
}

@(test)
baseline_selection_prefers_explicit :: proc(t: ^testing.T) {
	id, reason := select_baseline(true, 7, false, 0)
	testing.expect(t, id == 7 && reason == .None)
	id, reason = select_baseline(true, 7, true, 9)
	testing.expect(t, id == 7 && reason == .None)
	id, reason = select_baseline(false, 0, true, 9)
	testing.expect(t, id == 9 && reason == .None)
	_, reason = select_baseline(false, 0, false, 0)
	testing.expect_value(t, reason, Baseline_Reason.Missing_Baseline)
}

@(test)
changes_render_sorted_keys_and_nulls :: proc(t: ^testing.T) {
	backing := make([]u8, 1 << 16)
	defer delete(backing)
	arena: mem.Arena
	a := arena_of(backing, &arena)
	out := strings.builder_make(a)
	changes := []lv.Change{{path = "/0", before = `"x"`, has_before = true}, {path = "/1", after = `2`, has_after = true}}
	testing.expect(t, render_changes(&out, changes, a))
	testing.expect_value(t, strings.to_string(out),
		`[{"after":null,"before":"x","path":"/0"},{"after":2,"before":null,"path":"/1"}]` + "\n")
}

@(test)
diff_grammar :: proc(t: ^testing.T) {
	c: Diff_Command
	ok := parse_diff({"5", "--root", "/r", "--definition=" + DEFINITION, "--grant", "5@1", "--baseline", "4"}, &c)
	testing.expect(t, ok.status == .Ok && c.candidate == 5 && c.baseline == 4 && c.n == 1)
	for tail in ([][]string{
		{"05"}, {"5", "6"}, {"--bogus", "x"}, {"5", "--root"}, {"5", "--root="}, {"5", "--root", "rel"},
		{"5", "--root", "/r", "--root", "/r"}, {"5", "--grant", "5@0"}, {"5", "--grant", "5@4097"},
		{"5", "--root", "/r"}, {"5", "--baseline", "0"},
	}) {
		testing.expectf(t, parse_diff(tail, &c).status == .Usage, "%v", tail)
	}
	testing.expect_value(t, parse_diff({"--root", "/r"}, &c).message, "missing candidate session id")
	conflict := parse_diff({"5", "--root", "/r", "--definition", DEFINITION, "--grant", "5@1", "--grant", "5@2"}, &c)
	testing.expect_value(t, conflict.message, "conflicting grants for one session")
	testing.expect_value(t, parse_diff({"--help"}, &c).status, Command_Status.Help)
}

@(test)
promote_and_recover_grammar :: proc(t: ^testing.T) {
	p: Promote_Command
	testing.expect_value(t, parse_promote({"w.json", "--scope", "user"}, &p).status, Command_Status.Ok)
	testing.expect_value(t, parse_promote({}, &p).message, "missing workflow")
	testing.expect_value(t, parse_promote({"w", "--scope", "global"}, &p).message, "invalid scope")
	testing.expect_value(t, parse_promote({"w", "--scope"}, &p).status, Command_Status.Usage)
	testing.expect_value(t, parse_promote({"w", "--other", "x"}, &p).status, Command_Status.Usage)

	r: Recover_Command
	ok := parse_recover({"5", "--store", "/s", "--run-id", "6", "--from-step", "mid", "--authorize-launch", "--home", "/h"}, &r)
	testing.expect(t, ok.status == .Ok && r.session == 5 && r.new_id == 6 && len(r.grant) == 3)
	testing.expect_value(t, parse_recover({"--store", "/s"}, &r).message, "missing session id")
	base := []string{"5", "--store", "/s", "--run-id", "6"}
	both := parse_recover({"5", "--store", "/s", "--run-id", "6", "--from-step", "a", "--from-gate", "g", "--policy", "p"}, &r)
	testing.expect_value(t, both.message, "choose either --from-step or --from-gate")
	testing.expect_value(t, parse_recover(base, &r).message, "specify --from-step or --from-gate")
	for tail in ([][]string{
		{"5", "--store", "/s", "--run-id", "6", "--from-gate", "g"},
		{"5", "--store", "/s", "--run-id", "6", "--from-step", "a", "--policy", "p"},
		{"5", "--store", "/s", "--run-id", "5", "--from-step", "a"},
		{"5", "--store", "/s", "--run-id", "06", "--from-step", "a"},
		{"5", "--store", "/s", "--run-id", "6", "--from-step", "a", "--from-step", "b"},
		{"--bogus"},
	}) {
		testing.expectf(t, parse_recover(tail, &r).status == .Usage, "%v", tail)
	}
}

@(test)
start_routes_are_exclusive :: proc(t: ^testing.T) {
	cases := []struct {tail: []string, route: Start_Route, refusal: Start_Refusal}{
		{{"--help"}, .Standalone, .Help},
		{{}, .Standalone, .Empty},
		{{"--endpoint", "u", "f"}, .Standalone, .Remote_Unsupported},
		{{"--verify", "v", "--endpoint=u"}, .Standalone, .Remote_Unsupported},
		{{"--store", "/s", "--verify", "v", "f"}, .Review, .None},
		{{"--store", "/s", "--run-id", "1", "f"}, .Durable, .None},
		{{"f"}, .Standalone, .None},
		{{"f", "--store", "/s"}, .Standalone, .Misplaced_Store},
	}
	for c in cases {
		route, refusal := classify_start(c.tail)
		testing.expectf(t, route == c.route && refusal == c.refusal, "%v gave %v %v", c.tail, route, refusal)
	}
	testing.expect_value(t, start_exit(.Remote_Unsupported), EXIT_USAGE)
}
