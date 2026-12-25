#+test
#+build darwin
package main

// Agent workflows of the local instance commands, up to the point where a child
// would start. No agent process runs here; tests/instance_agents does that with
// fixture executables. Run with ODIN_TEST_THREADS=1 and a private TMPDIR.

import ins "../../instances"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
AGENT_PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`
@(private = "file")
LITERAL_PLAN :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Agents_Fixture :: struct {
	target:                 ins.Target,
	dir, definition, work, home: string,
}

@(private = "file")
agents_mkdir :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

// An instance created from the given definition, revision 1.
@(private = "file")
agents_fixture :: proc(t: ^testing.T, plan: string) -> Agents_Fixture {
	base := posix.getenv("TMPDIR")
	if base == nil { testing.fail_now(t, "TMPDIR is required") }
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil { testing.fail_now(t, "TMPDIR is unresolved") }
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/agents.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the private directory") }
	dir := strings.clone(string(buf[:n]), context.temp_allocator)
	f := Agents_Fixture{
		target = {fmt.tprintf("%s/store", dir), "local", .User},
		dir = dir, definition = fmt.tprintf("%s/plan.json", dir),
		work = fmt.tprintf("%s/work", dir), home = fmt.tprintf("%s/home", dir),
	}
	agents_mkdir(t, f.target.root)
	agents_mkdir(t, f.work)
	agents_mkdir(t, f.home)
	cpath := strings.clone_to_cstring(f.definition, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0)
	testing.expect_value(t, int(posix.write(fd, raw_data(plan), c.size_t(len(plan)))), len(plan))
	posix.close(fd)
	r := ins.execute(f.target, {verb = .Create, identity = "nightly", workflow = "report", display_name = "Nightly", definition = f.definition})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
	return f
}

@(private = "file")
agents_command :: proc(f: Agents_Fixture, verb: string, operands: []string) -> (int, string, string) {
	request, ok := instance_execution_parse(instance_execution_verb(verb), operands)
	if !ok { return 2, "usage", "" }
	b := strings.builder_make(context.temp_allocator)
	code, failure := instance_execution(f.target, request, {}, &b)
	return code, failure, strings.to_string(b)
}

@(private = "file")
agents_reload :: proc(f: Agents_Fixture, revision: string) -> (int, string, string) {
	return agents_command(f, "reload", {"--identity", "nightly", "--if-revision", revision, "--definition", f.definition})
}

@(private = "file")
agents_history :: proc(t: ^testing.T, f: Agents_Fixture) {
	code, why, rows := agents_command(f, "executions", {"--identity", "nightly"})
	testing.expect(t, code == 0 && why == "")
	testing.expect_value(t, rows, "[]\n")
}

@(private = "file")
agents_legacy_run :: proc(f: Agents_Fixture, executable: string) -> (int, string, string) {
	return agents_command(f, "run", {"--identity", "nightly", "--if-revision", "1", "--wait",
		"--authorize-launch", "--claude", executable, "--workdir", f.work, "--home", f.home})
}

// Merge one configuration patch and one environment variable set into the row.
@(private = "file")
agents_configure :: proc(t: ^testing.T, f: Agents_Fixture, text: string, env: []ins.Env_Var = nil) {
	value, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
	testing.expect(t, err == .None)
	testing.expect(t, ins.configuration_patch_ok(&value))
	r := ins.execute(f.target, {verb = .Update, identity = "nightly", keep_name = true, expected = 1, env = env, configuration = value})
	testing.expect_value(t, r.error, ins.Error.None)
	ins.result_release(&r)
}

@(test)
instance_agents_parse_only_the_documented_grant :: proc(t: ^testing.T) {
	head := []string{"--identity", "nightly", "--if-revision", "1"}
	parse :: proc(head, tail: []string) -> (Instance_Execution_Request, bool) {
		operands := make([dynamic]string, context.temp_allocator)
		append(&operands, ..head)
		append(&operands, ..tail)
		return instance_execution_parse(.Run, operands[:])
	}
	legacy := []string{"--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home"}
	r, ok := parse(head, legacy)
	testing.expect(t, ok && r.has_launch && r.launch.has_grant && !r.launch.profile_mode)
	testing.expect_value(t, r.launch.grant.executable, "/x/claude")
	r, ok = parse(head, {"--wait", "--max-steps", "5", "--authorize-launch", "--claude", "/x/claude",
		"--workdir", "/x/work", "--home", "/x/home", "--model", "fixture-m"})
	testing.expect(t, ok && r.launch.max_steps == 5 && r.launch.grant.model == "fixture-m")
	r, ok = parse(head, {"--authorize-launch", "--workdir", "/x/work", "--default-profile", "codex",
		"--profile", "codex", "/x/codex", "/x/private", "--grant-model", "fixture-m"})
	testing.expect(t, ok && r.has_launch && r.launch.profile_mode && r.launch.profile_count == 1)
	r, ok = parse(head, {"--wait"})
	testing.expect(t, ok && !r.has_launch)
	refused := [][]string{
		{"--max-steps", "5"},
		{"--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home", "--allow-model", "other"},
		{"--wait", "--wait"},
		{"--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home", "--store", "/x/s"},
		{"--pause-uncertain", "--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home"},
		{"--authorize-launch", "--claude", "/x/claude", "--workdir", "/x/work", "--home", "/x/home", "extra"},
	}
	for tail in refused {
		_, accepted := parse(head, tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
instance_agents_need_consent :: proc(t: ^testing.T) {
	f := agents_fixture(t, AGENT_PLAN)
	_, failure, _ := agents_reload(f, "1")
	testing.expect_value(t, failure, "")
	code, why, answer := agents_command(f, "run", {"--identity", "nightly", "--if-revision", "1"})
	testing.expect(t, code == 1 && answer == "")
	testing.expect_value(t, why, "LaunchNotAuthorized")
	agents_history(t, f)

	g := agents_fixture(t, LITERAL_PLAN)
	_, failure, _ = agents_reload(g, "1")
	testing.expect_value(t, failure, "")
	code, why, answer = agents_legacy_run(g, "/x/claude")
	testing.expect(t, code == 1 && answer == "")
	testing.expect_value(t, why, "LaunchNotNeeded")
	agents_history(t, g)
}

@(test)
instance_agents_refuse_settings_by_name :: proc(t: ^testing.T) {
	f := agents_fixture(t, AGENT_PLAN)
	agents_configure(t, f, `{"defaultVariables":{"a":1}}`, {{"SYNTH_KEY", "synthetic"}})
	code, why, answer := agents_reload(f, "2")
	testing.expect(t, code == 1 && answer == "")
	testing.expect_value(t, why, "Unsupported instance configuration fields: environmentVariables, defaultVariables")
	agents_history(t, f)

	g := agents_fixture(t, AGENT_PLAN)
	agents_configure(t, g, `{"nodePatches":{"secretnode":{}}}`)
	_, why, _ = agents_reload(g, "2")
	testing.expect_value(t, why, "NodePatchUnknown")
	testing.expect(t, !strings.contains(why, "secretnode"))
	agents_history(t, g)
}

@(test)
instance_agents_missing_executable_releases_the_run :: proc(t: ^testing.T) {
	f := agents_fixture(t, AGENT_PLAN)
	_, failure, _ := agents_reload(f, "1")
	testing.expect_value(t, failure, "")
	code, why, answer := agents_legacy_run(f, fmt.tprintf("%s/absent", f.dir))
	testing.expect(t, code == 1 && answer == "")
	testing.expect_value(t, why, "LaunchRefused: denied")
	agents_history(t, f)
	st: posix.stat_t
	testing.expect(t, posix.lstat(strings.clone_to_cstring(fmt.tprintf("%s/run-1.json", f.target.root), context.temp_allocator), &st) != .OK)
}
