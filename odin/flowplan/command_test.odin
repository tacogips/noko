#+test
package flowplan

import "core:fmt"
import "core:strings"
import "core:testing"
import "../agentaccess"

@(private = "file")
source_of :: proc(command: string, format := "noko-plan-2") -> string {
	return strings.concatenate({`{"format":"`, format, `","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"c","kind":"command","command":`,
		command, `}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`}, context.temp_allocator)
}

@(private = "file")
accepted :: proc(command: string, format := "noko-plan-2") -> bool {
	source := source_of(command, format)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return false}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, command = true, agent = true}).code == .None
}

@(private = "file")
BASE :: `{"argv":["/bin/echo"],"output":"stdout"}`

@(test)
command_grammar_and_its_neighbours :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, accepted(BASE))
	Row :: struct {good, bad: string}
	rows := [?]Row{
		{`{"argv":["/bin/echo","a b","$HOME",";",""],"output":"stdout"}`, `{"argv":[],"output":"stdout"}`},
		{`{"argv":["/bin/echo"],"output":"status"}`, `{"argv":["echo"],"output":"status"}`},
		{`{"argv":["/bin/echo"],"output":"report"}`, `{"argv":["/bin/../echo"],"output":"report"}`},
		{`{"argv":["/bin/echo","x"],"output":"stdout"}`, `{"argv":[{"param":"p"}],"output":"stdout"}`},
		{`{"argv":["/bin/echo"],"output":"stdout","cwd":"a/b"}`, `{"argv":["/bin/echo"],"output":"stdout","cwd":"/a"}`},
		{`{"argv":["/bin/echo"],"output":"stdout","cwd":"a"}`, `{"argv":["/bin/echo"],"output":"stdout","cwd":"a/../b"}`},
		{`{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"PATH","value":""}]}`, `{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"NOKO_X","value":""}]}`},
		{`{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"T","secret":"MY_TOKEN"}]}`, `{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"T","secret":"1BAD"}]}`},
		{`{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"T","value":"v"}]}`, `{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"T","value":"v","secret":"S"}]}`},
		{`{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"A","value":"1"},{"name":"B","value":"2"}]}`, `{"argv":["/bin/echo"],"output":"stdout","env":[{"name":"A","value":"1"},{"name":"A","value":"2"}]}`},
		{`{"argv":["/bin/echo"],"output":"stdout","timeoutMs":7200000}`, `{"argv":["/bin/echo"],"output":"stdout","timeoutMs":7200001}`},
		{`{"argv":["/bin/echo"],"output":"stdout","timeoutMs":1}`, `{"argv":["/bin/echo"],"output":"stdout","timeoutMs":0}`},
		{`{"argv":["/bin/echo"],"output":"status","accept":"any"}`, `{"argv":["/bin/echo"],"output":"stdout","accept":"any"}`},
		{`{"argv":["/bin/echo"],"output":"stdout","repeatable":true}`, `{"argv":["/bin/echo"],"output":"stdout","repeatable":1}`},
		{BASE, `{"argv":["/bin/echo"],"output":"stdout","shell":true}`},
		{BASE, `{"argv":["/bin/echo"]}`},
	}
	for row in rows {
		testing.expectf(t, accepted(row.good), "refused: %s", row.good)
		testing.expectf(t, !accepted(row.bad), "accepted: %s", row.bad)
	}
}

@(test)
older_formats_refuse_a_command :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, !accepted(BASE, "noko-plan-1"))
	testing.expect(t, !accepted(BASE, "noko-local-v1"))
}

@(test)
command_admission_needs_the_capability_and_keeps_the_record :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := source_of(`{"argv":["/bin/sh","-c","true"],"output":"report","cwd":"w","env":[{"name":"K","secret":"V"}],"timeoutMs":9,"accept":"any","repeatable":true}`)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	testing.expect(t, d.code == .None)
	defer release(&plan)
	testing.expect_value(t, admit(&plan, {roles = {.Compute}, agent = true}).code, Code.Denied)
	view, ok := command(&plan, 1)
	testing.expect(t, ok && view.cwd == "w" && view.args == 3 && view.env == 1 && view.timeout_ms == 9 &&
		view.output == .Report && view.accept_any && view.repeatable)
	arg, _ := command_arg(&plan, 1, 2)
	env, _ := command_env(&plan, 1, 0)
	testing.expect(t, arg == "true" && env.is_secret && env.name == "K" && env.secret == "V" && env.value == "")
	_, other := command(&plan, 0)
	testing.expect(t, !other)
	summary, _ := summary(&plan)
	testing.expect_value(t, summary.commands, u32(1))
}

@(test)
a_parameter_fills_an_argument_but_never_the_program :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"s","parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"c","kind":"command","command":{"argv":["/bin/echo",{"param":"p"}],"output":"stdout"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`
	plan, d := compile(transmute([]u8)string(source), {{name = "p", value = "bound value"}}, context.allocator)
	testing.expect_value(t, d.code, Code.None)
	defer release(&plan)
	arg, ok := command_arg(&plan, 1, 1)
	testing.expect(t, ok && arg == "bound value")
}

@(test)
an_entry_command_is_refused :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"c","nodes":[{"id":"c","kind":"command","command":{"argv":["/bin/true"],"output":"status"}}],"steps":[{"id":"c","nodeId":"c"}]}`
	_, d := compile(transmute([]u8)string(source), nil, context.allocator)
	testing.expect_value(t, d.code, Code.Invalid_Entry)
}

// A base entry literal feeding one command node "w". `base` and `root` are the
// extra members of that node; root "-" means the root does not redeclare it.
@(private = "file")
derived_command :: proc(base, root: string, base_kind := "command") -> (agentaccess.Access, Code) {
	body :: `"command":{"argv":["/bin/true"],"output":"status"}`
	member := body if base_kind == "command" else `"role":"assistant"`
	nodes := ""
	if root != "-" {nodes = fmt.tprintf(`"nodes":[{{"id":"w","kind":"command",%s%s}}],`, body, root)}
	source := fmt.tprintf(
		`{{"format":"noko-plan-2","id":"root","extends":"mid",%s"bases":[{{"id":"mid","extends":"base"}},{{"id":"base","entryStepId":"seed","nodes":[{{"id":"seed","kind":"literal","text":"x"}},{{"id":"w","kind":"%s",%s%s}}],"steps":[{{"id":"seed","nodeId":"seed"}},{{"id":"w","nodeId":"w"}}],"transitions":[{{"fromStepId":"seed","target":{{"kind":"local","toStepId":"w"}}}}]}}]}}`,
		nodes, base_kind, member, base)
	input := make([]u8, len(source), context.temp_allocator)
	copy(input, source)
	p, d := compile(input, nil, context.allocator)
	if d.code != .None {return {}, d.code}
	defer release(&p)
	i, _ := find_node(&p, "w")
	v, _ := node(&p, i)
	return v.access, .None
}

@(test)
command_access_inherits_like_an_agent_level :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Row :: struct {base, root: string, want: agentaccess.Access}
	rows := [?]Row{
		{"", `,"agentSandbox":"read-only"`, {.Read_Only, .Stated}},
		{`,"agentSandbox":"read-only"`, "-", {.Read_Only, .Stated}},
		{`,"agentSandbox":"read-only"`, "", {.Read_Only, .Stated}},
		{`,"agentSandbox":"read-only"`, `,"agentSandbox":"danger-full-access"`, {.Danger_Full_Access, .Stated}},
		{`,"agentSandbox":"danger-full-access"`, `,"agentSandbox":"workspace-write"`, {.Workspace_Write, .Stated}},
		{"", "", {.Danger_Full_Access, .Default}},
	}
	for row in rows {
		got, code := derived_command(row.base, row.root)
		testing.expect_value(t, code, Code.None)
		testing.expectf(t, got == row.want, "base=%q root=%q got=%v", row.base, row.root, got)
	}
	// A base node of another kind states nothing for the command.
	got, code := derived_command(`,"agentSandbox":"read-only"`, "", "agent")
	testing.expect_value(t, code, Code.None)
	testing.expect_value(t, got, agentaccess.Access{.Danger_Full_Access, .Default})
}
