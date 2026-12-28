#+test
#+build darwin
package runhost

import fr "../flowrun"
import rs "../runstate"
import statestep "../statestep"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
refused :: proc(rest: []string) -> bool {
	buf: [STATE_TOKENS]string
	_, _, _, ok := strip_state(rest, &buf)
	return !ok
}

// One byte over the longest name, or false and nothing to slice.
@(private = "file")
long_name :: proc(a: mem.Allocator) -> (string, bool) {
	name, err := strings.repeat("m", 129, a)
	if err != nil || len(name) != 129 {return "", false}
	return name, true
}

@(private = "file")
refuse_name :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
strip_state_accepts_one_directory :: proc(t: ^testing.T) {
	buf: [STATE_TOKENS]string
	out, grant, found, ok := strip_state({"a", "b"}, &buf)
	testing.expect(t, ok && !found && grant.dir == "" && len(out) == 2)
	// In every position, with the allowances on either side.
	for rest in ([][]string{
		{"--state", "/st", "--state-allow", "kv:a", "a", "b"},
		{"a", "--state", "/st", "b", "--state-allow", "kv:a"},
		{"--state-allow", "kv:a", "a", "b", "--state", "/st"},
	}) {
		got, g, present, good := strip_state(rest, &buf)
		testing.expect(t, good && present && slice.equal(got, []string{"a", "b"}))
		testing.expect(t, g.dir == "/st" && g.n == 1 && g.allow[0].kind == .Kv && g.allow[0].name == "a")
	}
	testing.expect(t, refused({"--state"}))
	testing.expect(t, refused({"--state", "st"}))
	testing.expect(t, refused({"--state", "/st", "--state", "/st"}))
	testing.expect(t, refused({"--state", "/st", "--state-allow"}))
	testing.expect(t, refused({"--state-allow", "kv:a"}))
	testing.expect(t, refused({"--state", "/st", "--state-allow", "foo:a"}))
	testing.expect(t, refused({"--state", "/st", "--state-allow", "kv:a", "--state-allow", "kv:a"}))
	eight := []string{"--state", "/st",
		"--state-allow", "kv:1", "--state-allow", "kv:2", "--state-allow", "kv:3", "--state-allow", "kv:4",
		"--state-allow", "kv:5", "--state-allow", "kv:6", "--state-allow", "kv:7", "--state-allow", "kv:8"}
	_, g, _, good := strip_state(eight, &buf)
	testing.expect(t, good && g.n == 8)
	nine := slice.concatenate([][]string{eight, {"--state-allow", "kv:9"}}, context.temp_allocator)
	testing.expect(t, refused(nine))

	// A typed caller gets the answer argv gets, before anything is sealed or
	// opened.
	req, kind := parse_request("resume", {"--store", "/tmp/store-s", "--run-id", "5", "--state", "/st"})
	if !testing.expect(t, kind == .Ok && state_request_ok(req)) {return}
	refused_name, refused_made := long_name(mem.Allocator{refuse_name, nil})
	testing.expect(t, !refused_made && refused_name == "", "a refused name was used")
	long, long_made := long_name(context.temp_allocator)
	if !testing.expect(t, long_made) {return}
	Row :: struct {text: string, entry: statestep.Allowance, ok: bool}
	for row in ([]Row{
		{"memory:notes", {.Memory, "notes"}, true},
		{"queue:chat-memory", {.Queue, "chat-memory"}, true},
		{"snapshot:notes", {.Snapshot, "notes"}, true},
		{"intent:notes:write", {.Intent, "notes:write"}, true},
		{"intent:notes:", {.Intent, "notes:"}, false},
		{"intent::write", {.Intent, ":write"}, false},
		{"intent:notes:write:other", {.Intent, "notes:write:other"}, false},
		{"queue:two.words", {.Queue, "two.words"}, false},
		{"memory:two words", {.Memory, "two words"}, false},
		{strings.concatenate({"memory:", long[:128]}, context.temp_allocator), {.Memory, long[:128]}, true},
		{strings.concatenate({"memory:", long}, context.temp_allocator), {.Memory, long}, false},
		{"kv:a\tb", {.Kv, "a\tb"}, false},
		{"kv:a\x7fb", {.Kv, "a\x7fb"}, false},
		{"kv:a\xffb", {.Kv, "a\xffb"}, false},
		{"kv:", {.Kv, ""}, false},
	}) {
		parsed := !refused({"--state", "/st", "--state-allow", row.text})
		typed := req
		typed.state_grant.allow[0], typed.state_grant.n = row.entry, 1
		testing.expectf(t, parsed == row.ok && state_request_ok(typed) == row.ok, "%q: argv %v", row.text, parsed)
	}
	// One name may be granted once for each kind.
	twice := req
	twice.state_grant.allow[0], twice.state_grant.allow[1], twice.state_grant.n = {.Kv, "a"}, {.Kv, "a"}, 2
	testing.expect(t, !state_request_ok(twice))
	twice.state_grant.allow[1] = {.Cache, "a"}
	testing.expect(t, state_request_ok(twice))
	testing.expect(t, !refused({"--state", "/st", "--state-allow", "kv:a", "--state-allow", "cache:a"}))
	// Eight entries fit and a count of nine is refused.
	full := req
	full.state_grant = g
	testing.expect(t, g.n == 8 && state_request_ok(full))
	full.state_grant.n = 9
	testing.expect(t, !state_request_ok(full))
}

@(test)
state_options_fit_with_every_other_option :: proc(t: ^testing.T) {
	state := []string{"--state", "/tmp/st",
		"--state-allow", "kv:1", "--state-allow", "kv:2", "--state-allow", "cache:3", "--state-allow", "cache:4",
		"--state-allow", "memory:m5", "--state-allow", "memory:m6", "--state-allow", "maintain:c7", "--state-allow", "maintain:c8"}
	grant := []string{"--commands", "/tmp/w", "--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp", "--model", "synthetic-model"}
	head := []string{"--store", "/tmp/store-s", "--run-id", "5"}
	run := slice.concatenate([][]string{head, state, grant, {"--max-steps", "3", "--deadline-ms", "60000", "/tmp/flow.json"}}, context.temp_allocator)
	testing.expect_value(t, len(run) - len(head), 34)
	req, kind := parse_request("run", run)
	testing.expect(t, kind == .Ok && req.state && req.commands && req.has_grant)
	testing.expect(t, req.state_grant.dir == "/tmp/st" && req.state_grant.n == 8 && req.file == "/tmp/flow.json")
	testing.expect(t, validate_request(req))
	resume := slice.concatenate([][]string{head, state, grant}, context.temp_allocator)
	req, kind = parse_request("resume", resume)
	testing.expect(t, kind == .Ok && req.state && req.state_grant.n == 8 && validate_request(req))
	// Each of these is a usage error with a state grant.
	base := []string{"--store", "/tmp/store-s", "--run-id", "5", "--state", "/tmp/st"}
	for extra in ([][]string{
		{"--catalog-snapshot", "01010101010101010101010101010101/t/3"},
		{"--param", "p=v", "/tmp/flow.json"},
		{"--allow-model", "m", "/tmp/flow.json"},
		{"--default-profile", "p", "/tmp/flow.json"},
		{"--profile", "p", "/tmp/flow.json"},
	}) {
		args := slice.concatenate([][]string{base, extra}, context.temp_allocator)
		_, k := parse_request("run", args)
		testing.expectf(t, k == .Usage, "%v", extra)
	}
}

@(test)
state_fingerprint_covers_directory_and_allowances :: proc(t: ^testing.T) {
	one := statestep.Allowance{.Kv, "a"}
	two := statestep.Allowance{.Cache, "b"}
	grant := State_Grant{dir = "/st", allow = {0 = one, 1 = two}, n = 2}
	req := Request{has_grant = true, grant = {model = "m"}, state = true, state_grant = grant}
	base := seal_of_request(req)
	swapped := req
	swapped.state_grant.allow[0], swapped.state_grant.allow[1] = two, one
	testing.expect(t, seal_of_request(swapped) == base)
	moved := req
	moved.state_grant.dir = "/su"
	testing.expect(t, seal_of_request(moved) != base)
	fewer := req
	fewer.state_grant.n = 1
	testing.expect(t, seal_of_request(fewer) != base)
	for changed in ([]statestep.Allowance{{.Kv, "c"}, {.Memory, "a"}}) {
		other := req
		other.state_grant.allow[0] = changed
		testing.expectf(t, seal_of_request(other) != base, "%v", changed)
	}
	// The other grants of the run are part of the same value.
	other_agent := req
	other_agent.grant.model = "n"
	testing.expect(t, seal_of_request(other_agent) != base)
}

@(test)
state_request_id_ignores_the_attempt :: proc(t: ^testing.T) {
	identity := rs.Identity{run_id = 1, definition = {0 = 1}, policy = {0 = 2}}
	// SHA-256("noko-state-step-1" ‖ run LE8 ‖ definition ‖ policy ‖ 3 LE4),
	// first 16 bytes, computed with Python hashlib.
	got := state_request_id(identity, 3)
	testing.expect_value(t, string(got[:]), "4bccbe755f587a6b15cf540731152713")
	// The identity and the serial are the only inputs: there is no attempt.
	changed := [4]rs.Identity{identity, identity, identity, identity}
	changed[1].run_id = 2
	changed[2].definition[31] = 1
	changed[3].policy[31] = 1
	for other, i in changed {
		id := state_request_id(other, 3)
		testing.expect_value(t, id == got, i == 0)
	}
	next := state_request_id(identity, 4)
	testing.expect(t, next != got)
}

@(test)
records_failures_hold_no_input :: proc(t: ^testing.T) {
	MARKER :: "canary-5b7e-state"
	slot := new(Records_Slot)
	defer free(slot)
	slot.a = context.allocator
	// Refused for its scope before any directory is opened.
	slot.view = {op = .Kv_Set, config = `{"scope":"` + MARKER + `","key":"` + MARKER + `","value":"{{v}}"}`}
	slot.workflow = "flow"
	slot.node, slot.step = "n", "s"
	slot.grant.dir = "/nonexistent-state"
	slot.limit = 4096
	pool := new(fr.Effect_Pool)
	defer free(pool)
	defer fr.effect_pool_destroy(pool)
	if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, fr.native_now_ms(), 60000)) {return}
	eff := fr.Effect{kind = .Records, ticket = {run_id = 9, serial = 1}, input = `{"v":"` + MARKER + `"}`}
	job, started := fr.effect_pool_begin_command(pool, eff, {ctx = slot, run = records_work})
	if !testing.expect(t, started) {return}
	fr.effect_pool_join(pool, job)
	testing.expect(t, job.status == .Failed && job.command_failed)
	evidence := job.out[:job.n]
	testing.expect(t, !strings.contains(string(evidence), MARKER))
	row: [COMMAND_METADATA_BYTES + 1]u8
	n, ok := step_failure_text(.Records, evidence, row[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(row[:n]), `{"status":"failed","op":"noko/kv-set","reason":"denied"}`)
}
