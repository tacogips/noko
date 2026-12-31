#+build darwin
package main

// `noko task list|show|run|answer|decide`
// (docs/migration/noko-task-command-parity.md). Arguments and configuration are
// refused before any store access. Output is written only after the read or the
// confirmed commit. Real execution of `run` lives in task_run_darwin.odin.

import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"
import pdfcli "../../pdfcli"
import tc "../../taskcommand"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"

TASK_COMMAND_USAGE :: "usage: noko task list [--output text|json] [--limit N] [--state S] [--intent ID] [--workflow NAME]\n" +
	"       noko task show ID\n" +
	"       noko task run ID [--dry-run]\n" +
	"       noko task answer ID --question Q [--answer-json JSON|--answer-file PATH|--text S|--option S|--use-default] [--principal P]\n" +
	"       noko task decide ID --accept|--reject|--rerun|--cancel --expected-version V [--decision-id D] [--principal P]\n" +
	"Each accepts --local-root BASE.\n" +
	"Dry-run previews the stored task. Start checks the stored limits and recorded history.\n" +
	"A completed run exits 0. Read taskState in the receipt for required decisions.\n"

@(private = "file")
ANSWER_FILE_BYTES :: 256 * 1024

@(private)
command_fail :: proc(message: string, code := 1) -> int {
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
command_env :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return "" if value == nil else string(value)
}

task_command_selected :: proc(tail: []string) -> bool {
	if len(tail) == 0 {return false}
	_, known := tc.verb_of(tail[0])
	return known
}

// An explicit root selects its database directly and never falls back.
@(private = "file")
command_database :: proc(command: ^tc.Command, arena: mem.Allocator) -> (database, invalid: string) {
	if .Local_Root not_in command.seen {
		return trl.resolve_database(command_env("HOME"), command_env("XDG_CONFIG_HOME"), arena)
	}
	base := command.values[.Local_Root]
	database = strings.concatenate({base, "/sessions/runtime-message-log.sqlite"}, arena)
	if len(base) == 0 || base[0] != '/' || !tr.database_path_ok(database) {
		return "", "invalid configuration: --local-root must be an absolute path"
	}
	return database, ""
}

task_command_main :: proc(tail: []string) -> int {
	command, usage, parsed := tc.parse(tail)
	if !parsed {
		_ = pdfcli.write_all(.Err, usage.before)
		_ = pdfcli.write_all(.Err, usage.option)
		_ = command_fail(usage.after)
		_ = pdfcli.write_all(.Err, TASK_COMMAND_USAGE)
		return 2
	}
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return command_fail("noko task: error: out of memory")}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	database, invalid := command_database(&command, arena)
	if invalid != "" {return command_fail(invalid, 2)}
	switch command.verb {
	case .List, .Show: return command_read(database, &command, arena)
	case .Run: return command_run(database, &command, arena)
	case .Answer: return command_answer(database, &command, arena)
	case .Decide: return command_decide(database, &command, arena)
	}
	return command_fail("unknown task command", 2)
}

@(private = "file")
command_print :: proc(line: string, arena: mem.Allocator) -> int {
	return 0 if pdfcli.write_all(.Out, strings.concatenate({line, "\n"}, arena)) else 1
}

// Exact matches. An absent field cannot match.
@(private = "file")
command_matches :: proc(command: ^tc.Command, task: tc.Json) -> bool {
	if .State in command.seen {
		state, found := tc.json_string(task, "state")
		if !found || state != command.values[.State] {return false}
	}
	if .Intent in command.seen {
		intent, found := tc.json_string(task, "intentId")
		if !found || intent != command.values[.Intent] {return false}
	}
	if .Workflow in command.seen {
		name, found := command_workflow(task)
		if !found || name != command.values[.Workflow] {return false}
	}
	return true
}

@(private = "file")
command_workflow :: proc(task: tc.Json) -> (string, bool) {
	plan, _ := tc.json_get(task, "plan")
	if kind, _ := tc.json_string(plan, "kind"); kind != "workflow" {return "", false}
	workflow, _ := tc.json_get(plan, "workflow")
	return tc.json_string(workflow, "name")
}

@(private = "file")
command_read :: proc(database: string, command: ^tc.Command, arena: mem.Allocator) -> int {
	rows, failed := trl.read_tasks(database, command.id, arena)
	if failed != "" {return command_fail(failed)}
	if command.verb == .Show {
		if len(rows) == 0 {return command_fail("task not found")}
		return command_print(rows[0], arena)
	}
	limit := max(int)
	if .Limit in command.seen {limit, _ = tc.limit_of(command.values[.Limit])}
	json := command.values[.Output] == "json"
	filtered := .State in command.seen || .Intent in command.seen || .Workflow in command.seen
	// Every row is checked before any is selected, so a corrupt row is never
	// hidden by a filter or a limit.
	tasks := make([]tc.Json, len(rows), arena)
	if json || filtered {
		for payload, i in rows {
			task, ok := tc.json_parse(payload, arena)
			if !ok || task.kind != .Object {return command_fail("invalid task payload")}
			tasks[i] = task
		}
	}
	out := strings.builder_make(arena)
	if json {strings.write_string(&out, `{"tasks":[`)}
	count := 0
	for payload, i in rows {
		if count >= limit {break}
		if filtered && !command_matches(command, tasks[i]) {continue}
		if json {
			if count > 0 {strings.write_byte(&out, ',')}
			tc.json_write(&out, tasks[i], true, arena)
		} else {
			strings.write_string(&out, payload)
			strings.write_byte(&out, '\n')
		}
		count += 1
	}
	if json {strings.write_string(&out, "]}\n")}
	return 0 if pdfcli.write_all(.Out, strings.to_string(out)) else 1
}

@(private = "file")
command_run :: proc(database: string, command: ^tc.Command, arena: mem.Allocator) -> int {
	preview := .Dry_Run in command.seen
	rows, failed := trl.read_tasks(database, command.id, arena)
	if failed != "" {return command_fail(failed)}
	if len(rows) == 0 {return command_fail("task not found" if preview else "task is not runnable")}
	task, ok := tc.json_parse(rows[0], arena)
	if !ok || task.kind != .Object {return command_fail("invalid task payload")}
	if preview {
		// Only the known typed fields are printed, in the historical order.
		typed, decoded := tc.decode_record(task, .Task, arena)
		if !decoded {return command_fail("invalid task payload")}
		return command_print(tc.json_text(typed, false, arena), arena)
	}
	state, _ := tc.json_string(task, "state")
	_, planned := command_workflow(task)
	if (state != "ready" && state != "scheduled") || !planned {return command_fail("task is not runnable")}
	return task_run_main(database, command.id, task, arena)
}

@(private)
command_suffix :: proc(arena: mem.Allocator) -> string {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	out := make([]u8, 2 * len(raw), arena)
	for b, i in raw {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 15]
	}
	return string(out)
}

// A bounded regular local file.
@(private = "file")
command_answer_file :: proc(path: string, arena: mem.Allocator) -> (data: string, ok: bool) {
	name := strings.clone_to_cstring(path, arena)
	fd := posix.open(name, {.NONBLOCK, .CLOEXEC}, {})
	if i32(fd) < 0 {return}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(transmute(posix._mode_t)st.st_mode) & 0o170000 != 0o100000 {return}
	buffer := make([]u8, ANSWER_FILE_BYTES + 1, arena)
	done := 0
	for done < len(buffer) {
		remaining := len(buffer) - done
		n := posix.read(fd, raw_data(buffer[done:]), uint(remaining))
		if n < 0 {return}
		if n == 0 {break}
		done += int(n)
	}
	if done > ANSWER_FILE_BYTES {return}
	return string(buffer[:done]), true
}

@(private = "file")
command_principal :: proc(command: ^tc.Command) -> string {
	return command.values[.Principal] if .Principal in command.seen else "local"
}

@(private = "file")
command_now :: proc() -> tr.Instant {
	return tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
}

@(private = "file")
command_answer :: proc(database: string, command: ^tc.Command, arena: mem.Allocator) -> int {
	input := trl.Answer_Input{
		task = command.id,
		question = command.values[.Question],
		question_given = .Question in command.seen,
		principal = command_principal(command),
		unique = command_suffix(arena),
	}
	// The first supplied source wins and no other source is tried after it fails.
	switch {
	case .Answer_Json in command.seen:
		input.source, input.value = .Json, command.values[.Answer_Json]
	case .Answer_File in command.seen:
		input.source = .Json
		data, ok := command_answer_file(command.values[.Answer_File], arena)
		if ok {
			input.value = data
		} else {
			input.failure = "answer file is not readable"
		}
	case .Text in command.seen:
		input.source, input.value = .Text, command.values[.Text]
	case .Option_Value in command.seen:
		input.source, input.value = .Text, command.values[.Option_Value]
	case .Use_Default in command.seen:
		input.source = .Default
	}
	if failure := trl.answer_task(database, input, command_now(), arena); failure != "" {return command_fail(failure)}
	out := strings.builder_make(arena)
	strings.write_string(&out, `{"state":"scheduled","taskId":`)
	tc.json_write_string(&out, command.id)
	strings.write_byte(&out, '}')
	return command_print(strings.to_string(out), arena)
}

@(private = "file")
command_decide :: proc(database: string, command: ^tc.Command, arena: mem.Allocator) -> int {
	choice, one := tc.chosen(command^)
	if !one {return command_fail("select one decision")}
	if .Expected_Version not_in command.seen {return command_fail("--expected-version is required")}
	expected, numeric := tc.version_of(command.values[.Expected_Version])
	if !numeric {return command_fail("invalid expected version")}
	input := trl.Decide_Input{
		task = command.id,
		principal = command_principal(command),
		decision_id = command.values[.Decision_Id] if .Decision_Id in command.seen else strings.concatenate({"decision-", command_suffix(arena)}, arena),
		expected = expected,
		choice = choice,
	}
	if input.decision_id == "" {return command_fail("invalid decision id")}
	if failure := trl.decide_recovering(database, input, command_now(), arena); failure != "" {return command_fail(failure)}
	out := strings.builder_make(arena)
	strings.write_string(&out, `{"decision":`)
	tc.json_write_string(&out, tc.choice_name(choice))
	strings.write_string(&out, `,"taskId":`)
	tc.json_write_string(&out, command.id)
	strings.write_byte(&out, '}')
	return command_print(strings.to_string(out), arena)
}
