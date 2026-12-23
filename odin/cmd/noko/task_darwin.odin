#+build darwin
package main

// `noko task`: the product forms of local task handover packets
// (docs/migration/noko-task-handover-packets.md). Arguments are matched
// literally. Invalid forms exit 2 before any store is touched.

import "core:strings"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import th "../../taskhandover"
import workcli "../../workcli"
import gql "../../../vendor/odin-graphql/graphql"

TASK_HELP :: "usage: noko task bind S TASK --run-id ID --question-id Q --if-revision N W\n" +
	"       noko task handover S TASK --reason manual W\n" +
	"       noko task seal S TASK --request-id ID W\n" +
	"       noko task handovers S TASK [--handover-id ID]\n" +
	"       noko task awaiting S [--trait NAME]...\n" +
	"       noko task serve S --profile request --task TASK --generation G --allow handover --once\n" +
	"       noko task serve S --profile packet --task TASK --once\n" +
	"       noko task serve S --profile awaiting --once\n" +
	"       noko task head S TASK\n" +
	"       noko task serve --attempts --help\n" +
	"       noko task takeover --help\n" +
	"       noko task reconcile --expired-leases [--dry-run]\n" +
	"       noko task list|show|run|answer|decide (legacy work tasks, same database as reconcile)\n" +
	"S is --store ROOT --topic topic:SLUG. ROOT is the absolute private run store.\n" +
	"W is --profile local --target local --operation noko.task.VERB --write --expected V.\n" +
	"V is the current task generation, zero for the first bind.\n" +
	"TASK is t- followed by 1 to 32 lowercase letters or digits.\n" +
	"bind takes a run parked at a boolean question by noko workflow run --store.\n" +
	"handover records a deferred request. seal publishes the packet. Neither one\n" +
	"claims, starts, stops or resumes a worker.\n"

// S: --store ROOT --topic TOPIC.
task_scope_args :: proc(args: []string) -> (root, topic: string, ok: bool) {
	if len(args) < 4 || args[0] != "--store" || args[2] != "--topic" { return }
	if !workcli.path_ok(args[1]) || !th.topic_ok(args[3]) { return }
	return args[1], args[3], true
}

// Canonical unsigned decimal, without a sign or a leading zero.
task_parse_u64 :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || (len(s) > 1 && s[0] == '0') { return 0, false }
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' { return 0, false }
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 { return 0, false }
		v = v * 10 + d
	}
	return v, true
}

// W: the literal operator write tail of exactly the named leaf.
task_write_tail :: proc(args: []string, leaf: string) -> (expected: u64, ok: bool) {
	if len(args) != 9 || args[0] != "--profile" || args[1] != "local" || args[2] != "--target" || args[3] != "local" ||
	   args[4] != "--operation" || args[6] != "--write" || args[7] != "--expected" {
		return 0, false
	}
	if len(args[5]) != len("noko.task.") + len(leaf) || !strings.has_prefix(args[5], "noko.task.") || !strings.has_suffix(args[5], leaf) {
		return 0, false
	}
	return task_parse_u64(args[8])
}

@(private = "file")
task_usage :: proc() -> int {
	_ = pdfcli.write_all(.Err, TASK_HELP)
	return 2
}

@(private = "file")
task_print :: proc(value: gql.Value, built: bool, code: runhost.Task_Code) -> int {
	if !built {
		_ = pdfcli.write_all(.Err, "noko task: error: out of memory\n")
		return 1
	}
	b := strings.builder_make(context.temp_allocator)
	task_json(&b, value)
	strings.write_byte(&b, '\n')
	if code == .None { runhost.task_cut("task_before_reply") }
	if !pdfcli.write_all(.Out, strings.to_string(b)) { return 1 }
	return 0 if code == .None else 1
}

// seal also reports the committed counters that a claim grant must name.
@(private = "file")
task_seal_value :: proc(task: string, change: ^runhost.Task_Change, code: runhost.Task_Code) -> (gql.Value, bool) {
	arena := context.temp_allocator
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	ok := code == .None
	id, ok_id := task_text_value(runhost.task_text(&change.id), arena)
	generation, ok_generation := task_u64_value(change.generation, arena)
	revision, ok_revision := task_u64_value(change.revision, arena)
	version, ok_version := task_u64_value(change.version, arena)
	fence, ok_fence := task_u64_value(change.fence, arena)
	if !ok_id || !ok_generation || !ok_revision || !ok_version || !ok_fence { return {}, false }
	null := gql.v_null()
	return task_object(arena, {
		{name = "taskId", value = gql.v_str(task) if ok else null},
		{name = "taskState", value = gql.v_str("waiting") if ok else null},
		{name = "handoverId", value = id if ok else null},
		{name = "generation", value = generation if ok else null},
		{name = "revision", value = revision if ok else null},
		{name = "version", value = version if ok else null},
		{name = "fence", value = fence if ok else null},
		{name = "errors", value = errors},
	})
}

@(private = "file")
task_head_value :: proc(task: string, head: runhost.Task_Head, generation: u64, code: runhost.Task_Code) -> (gql.Value, bool) {
	arena := context.temp_allocator
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	g, ok_generation := task_u64_value(generation, arena)
	revision, ok_revision := task_u64_value(head.revision, arena)
	version, ok_version := task_u64_value(head.version, arena)
	fence, ok_fence := task_u64_value(head.fence, arena)
	if !ok_generation || !ok_revision || !ok_version || !ok_fence { return {}, false }
	ok := code == .None
	null := gql.v_null()
	return task_object(arena, {
		{name = "taskId", value = gql.v_str(task) if ok else null},
		{name = "generation", value = g if ok else null},
		{name = "revision", value = revision if ok else null},
		{name = "version", value = version if ok else null},
		{name = "fence", value = fence if ok else null},
		{name = "errors", value = errors},
	})
}

// The payload of bind and seal: taskId, taskState, one extra member and errors.
@(private = "file")
task_change_value :: proc(task, state, key, value: string, code: runhost.Task_Code) -> (gql.Value, bool) {
	arena := context.temp_allocator
	errors, errors_ok := task_errors_value(code, arena)
	if !errors_ok { return {}, false }
	ok := code == .None
	return task_object(arena, {
		{name = "taskId", value = gql.v_str(task) if ok else gql.v_null()},
		{name = "taskState", value = gql.v_str(state) if ok else gql.v_null()},
		{name = key, value = gql.v_str(value) if ok else gql.v_null()},
		{name = "errors", value = errors},
	})
}

task_main :: proc(tail: []string) -> int {
	// The attempt forms are chosen before packet scope parsing.
	if task_attempts_selected(tail) { return task_attempts_main(tail) }
	flowrun.native_ignore_sigpipe()
	if len(tail) >= 1 && (tail[len(tail) - 1] == "--help" || tail[len(tail) - 1] == "-h") && len(tail) <= 2 {
		return 0 if pdfcli.write_all(.Out, TASK_HELP) else 1
	}
	// Reconcile reads the configured runtime database, not a --store scope.
	if len(tail) >= 1 && tail[0] == "reconcile" { return task_reconcile_main(tail[1:]) }
	// The legacy work task verbs read that same database.
	if task_command_selected(tail) { return task_command_main(tail) }
	if len(tail) < 5 { return task_usage() }
	verb := tail[0]
	root, topic, scoped := task_scope_args(tail[1:])
	if !scoped { return task_usage() }
	rest := tail[5:]
	a := task_allocator()
	defer task_allocator_report()
	arena := context.temp_allocator
	switch verb {
	case "head":
		if len(rest) != 1 || !th.task_id_ok(rest[0]) { return task_usage() }
		head, generation, code := runhost.task_head(root, topic, rest[0])
		value, built := task_head_value(rest[0], head, generation, code)
		return task_print(value, built, code)
	case "bind":
		if len(rest) != 16 || !th.task_id_ok(rest[0]) || rest[1] != "--run-id" || rest[3] != "--question-id" || rest[5] != "--if-revision" { return task_usage() }
		run_id, run_ok := task_parse_u64(rest[2])
		revision, revision_ok := task_parse_u64(rest[6])
		expected, tail_ok := task_write_tail(rest[7:], "bind")
		if !run_ok || run_id == 0 || !th.question_id_ok(rest[4]) || !revision_ok || revision == 0 || !tail_ok { return task_usage() }
		change, code := runhost.task_bind(root, topic, rest[0], run_id, rest[4], revision, expected, a)
		generation, generation_ok := runtime_decimal(change.generation, arena)
		value, built := task_change_value(rest[0], "running", "generation", generation, code)
		return task_print(value, built && generation_ok, code)
	case "handover":
		if len(rest) != 12 || !th.task_id_ok(rest[0]) || rest[1] != "--reason" { return task_usage() }
		expected, tail_ok := task_write_tail(rest[3:], "handover")
		if !tail_ok || expected == 0 { return task_usage() }
		change, code := runhost.task_request(root, topic, rest[0], expected, rest[2], a)
		value, built := task_mutation_value(rest[0], &change, code, arena)
		return task_print(value, built, code)
	case "seal":
		if len(rest) != 12 || !th.task_id_ok(rest[0]) || rest[1] != "--request-id" || !th.request_id_ok(rest[2]) { return task_usage() }
		expected, tail_ok := task_write_tail(rest[3:], "seal")
		if !tail_ok || expected == 0 { return task_usage() }
		change, code := runhost.task_seal(root, topic, rest[0], rest[2], expected, a)
		value, built := task_seal_value(rest[0], &change, code)
		return task_print(value, built, code)
	case "handovers":
		if (len(rest) != 1 && len(rest) != 3) || !th.task_id_ok(rest[0]) { return task_usage() }
		handover := ""
		if len(rest) == 3 {
			if rest[1] != "--handover-id" || !th.handover_id_ok(rest[2]) { return task_usage() }
			handover = rest[2]
		}
		sealed, found, code := runhost.task_lookup(root, topic, rest[0], handover, a)
		value, built := task_lookup_value(&sealed, found, code, arena)
		return task_print(value, built, code)
	case "awaiting":
		if len(rest) % 2 != 0 || len(rest) > 2 * th.MAX_TRAITS { return task_usage() }
		traits: [th.MAX_TRAITS]string
		n := 0
		for i := 0; i < len(rest); i += 2 {
			if rest[i] != "--trait" || !th.trait_ok(rest[i + 1]) { return task_usage() }
			traits[n] = rest[i + 1]
			n += 1
		}
		items, code := runhost.task_awaiting(root, topic, n > 0, traits[:n], a)
		defer delete(items, a)
		value, built := task_awaiting_value(items, code, arena)
		return task_print(value, built, code)
	case "serve":
		return task_serve_main(root, topic, rest)
	}
	return task_usage()
}
