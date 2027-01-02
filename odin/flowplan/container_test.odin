#+test
package flowplan

import "core:strings"
import "core:testing"

@(private = "file")
NODE_OPEN :: `{"id":"c","kind":"container","container":`

@(private = "file")
plan_of :: proc(node: string, format := "noko-plan-2", extra := "") -> string {
	return strings.concatenate({`{"format":"`, format, `","id":"t","entryStepId":"s",`, extra,
		`"nodes":[{"id":"s","kind":"literal","text":"hi"},`, node,
		`],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`}, context.temp_allocator)
}

@(private = "file")
node_of :: proc(body: string) -> string {
	return strings.concatenate({NODE_OPEN, body, `}`}, context.temp_allocator)
}

@(private = "file")
compiled :: proc(source: string) -> (Plan, Diagnostic) {
	return compile(transmute([]u8)source, nil, context.allocator)
}

@(private = "file")
accepted :: proc(source: string) -> bool {
	plan, d := compiled(source)
	if d.code != .None {return false}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, kinds = {.Container}}).code == .None
}

// The last member name of a location; array indexes have no name.
@(private = "file")
member_of :: proc(at: Location) -> string {
	at := at
	for i := int(at.count) - 1; i >= 0; i -= 1 {
		if at.segments[i].field != "" {return at.segments[i].field}
	}
	return ""
}

@(private = "file")
text_of :: proc(n: int) -> string {
	return strings.repeat("a", n, context.temp_allocator)
}

@(private = "file")
with_member :: proc(member: string) -> string {
	return strings.concatenate({`{"command":["wc"],"output":"stdout",`, member, `}`}, context.temp_allocator)
}

@(private = "file")
cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(private = "file")
args_of :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"command":["wc"`)
	for _ in 1 ..< n {strings.write_string(&b, `,"x"`)}
	strings.write_string(&b, `],"output":"stdout"}`)
	return strings.to_string(b)
}

@(test)
container_grammar_accepts_the_table :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	good := [?]string{
		`{"command":["wc","-c"],"output":"stdout"}`,
		`{"command":["/usr/bin/wc"],"output":"status"}`,
		`{"command":["./run"],"output":"report"}`,
		`{"command":["wc",""],"output":"stdout"}`,
		args_of(64),
		cat(`{"command":["`, text_of(1023), `"],"output":"stdout"}`),
		cat(`{"command":["wc","`, text_of(4096), `"],"output":"stdout"}`),
		with_member(`"profile":"Tools_1-a"`),
		cat(`{"command":["wc"],"output":"stdout","profile":"`, text_of(64), `"}`),
		with_member(`"profile":"tools","image":"tools:1"`),
		with_member(`"runtime":"docker","image":"reg.example/a@sha256:ab"`),
		with_member(`"runtime":"podman","image":"x"`),
		with_member(`"runtime":"apple-container","image":"x"`),
		cat(`{"command":["wc"],"output":"stdout","runtime":"docker","image":"`, text_of(512), `"}`),
		with_member(`"env":[{"name":"A","value":""},{"name":"B","secret":"MY_TOKEN"}]`),
		with_member(`"cwd":"/"`),
		with_member(`"cwd":"/a b/c"`),
		cat(`{"command":["wc"],"output":"stdout","cwd":"/`, text_of(1022), `"}`),
		with_member(`"workspace":{"mode":"ephemeral"}`),
		with_member(`"workspace":{"mode":"ephemeral","mountPath":"/tmp"}`),
		with_member(`"workspace":{"mode":"ephemeral","mountPath":"/devices"}`),
		with_member(`"workspace":{"mode":"ephemeral","mountPath":"/var/lib"}`),
		with_member(`"resources":{}`),
		with_member(`"resources":{"cpuMax":1,"memoryMaxMb":64,"pidsMax":16}`),
		with_member(`"resources":{"cpuMax":4,"memoryMaxMb":4096,"pidsMax":512}`),
		with_member(`"networkPolicy":"disabled"`),
		with_member(`"networkPolicy":"denied"`),
		with_member(`"networkPolicy":"none"`),
		with_member(`"timeoutMs":1`),
		with_member(`"timeoutMs":3600000`),
		`{"command":["wc"],"output":"status","accept":"any"}`,
		with_member(`"accept":"success"`),
		with_member(`"repeatable":false`),
	}
	for body in good {
		testing.expectf(t, accepted(plan_of(node_of(body))), "refused: %s", body)
	}
}

@(test)
container_grammar_refuses_each_rule :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Row :: struct {body: string, code: Code, member: string}
	rows := [?]Row{
		{`{"output":"stdout"}`, .Missing_Field, "command"},
		{`{"command":["wc"]}`, .Missing_Field, "output"},
		{`{"command":[],"output":"stdout"}`, .Count_Limit, "command"},
		{args_of(65), .Count_Limit, "command"},
		{`{"command":[""],"output":"stdout"}`, .Invalid_Value, "command"},
		{`{"command":["-c"],"output":"stdout"}`, .Invalid_Value, "command"},
		{`{"command":["a/../b"],"output":"stdout"}`, .Invalid_Value, "command"},
		{`{"command":[".."],"output":"stdout"}`, .Invalid_Value, "command"},
		{`{"command":["a{{b"],"output":"stdout"}`, .Invalid_Value, "command"},
		{`{"command":["a\nb"],"output":"stdout"}`, .Invalid_Value, "command"},
		{cat(`{"command":["`, text_of(1024), `"],"output":"stdout"}`), .Invalid_Text, "command"},
		{cat(`{"command":["wc","`, text_of(4097), `"],"output":"stdout"}`), .Invalid_Text, "command"},
		{`{"command":[{"param":"p"}],"output":"stdout"}`, .Wrong_Type, "command"},
		{`{"command":["wc"],"output":"text"}`, .Unsupported, "output"},
		{with_member(`"profile":"default"`), .Invalid_Value, "profile"},
		{with_member(`"profile":"docker"`), .Invalid_Value, "profile"},
		{with_member(`"profile":"-a"`), .Invalid_Value, "profile"},
		{cat(`{"command":["wc"],"output":"stdout","profile":"`, text_of(65), `"}`), .Invalid_Text, "profile"},
		{with_member(`"runtime":"lxc","image":"x"`), .Unsupported, "runtime"},
		{with_member(`"runtime":"docker"`), .Invalid_Value, "runtime"},
		{with_member(`"image":"x"`), .Invalid_Value, "image"},
		{with_member(`"profile":"tools","runtime":"docker","image":"x"`), .Invalid_Value, "runtime"},
		{with_member(`"runtime":"docker","image":"-x"`), .Invalid_Value, "image"},
		{with_member(`"runtime":"docker","image":"a b"`), .Invalid_Value, "image"},
		{cat(`{"command":["wc"],"output":"stdout","runtime":"docker","image":"`, text_of(513), `"}`), .Invalid_Text, "image"},
		{with_member(`"env":[{"name":"A","value":"1\r2"}]`), .Invalid_Text, "value"},
		{with_member(`"env":[{"name":"A","value":"1\n2"}]`), .Invalid_Text, "value"},
		{with_member(`"env":[{"name":"NOKO_X","value":""}]`), .Invalid_Value, "name"},
		{with_member(`"env":[{"name":"LD_PRELOAD","value":""}]`), .Invalid_Value, "name"},
		{with_member(`"cwd":"a"`), .Invalid_Value, "cwd"},
		{with_member(`"cwd":"/a/"`), .Invalid_Value, "cwd"},
		{with_member(`"cwd":"/a/../b"`), .Invalid_Value, "cwd"},
		{with_member(`"cwd":"/a\tb"`), .Invalid_Value, "cwd"},
		{with_member(`"workspace":{}`), .Missing_Field, "mode"},
		{with_member(`"workspace":{"mode":"persistent"}`), .Unsupported, "mode"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/proc"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/sys/x"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/var"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/var/run/x"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/a b"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/a:b"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/a,b"}`), .Invalid_Value, "mountPath"},
		{with_member(`"workspace":{"mode":"ephemeral","mountPath":"/a=b"}`), .Invalid_Value, "mountPath"},
		{with_member(`"resources":{"cpuMax":0}`), .Invalid_Value, "cpuMax"},
		{with_member(`"resources":{"cpuMax":5}`), .Invalid_Value, "cpuMax"},
		{with_member(`"resources":{"memoryMaxMb":63}`), .Invalid_Value, "memoryMaxMb"},
		{with_member(`"resources":{"memoryMaxMb":4097}`), .Invalid_Value, "memoryMaxMb"},
		{with_member(`"resources":{"pidsMax":15}`), .Invalid_Value, "pidsMax"},
		{with_member(`"resources":{"pidsMax":513}`), .Invalid_Value, "pidsMax"},
		{with_member(`"networkPolicy":"host"`), .Unsupported, "networkPolicy"},
		{with_member(`"timeoutMs":0`), .Invalid_Value, "timeoutMs"},
		{with_member(`"timeoutMs":3600001`), .Invalid_Value, "timeoutMs"},
		{`{"command":["wc"],"output":"stdout","accept":"any"}`, .Invalid_Value, "accept"},
		{with_member(`"repeatable":1`), .Wrong_Type, "repeatable"},
	}
	for row in rows {
		plan, d := compiled(plan_of(node_of(row.body)))
		if d.code == .None {release(&plan)}
		testing.expectf(t, d.code == row.code, "%s: code %v, expected %v", row.body, d.code, row.code)
		testing.expectf(t, member_of(d.at) == row.member, "%s: at %q, expected %q", row.body, member_of(d.at), row.member)
	}
	// Members that no container node takes, and the older formats.
	unknown := with_member(`"build":{}`)
	plan, d := compiled(plan_of(node_of(unknown)))
	if d.code == .None {release(&plan)}
	testing.expect_value(t, d.code, Code.Unsupported)
	base := `{"command":["wc"],"output":"stdout"}`
	testing.expect(t, !accepted(plan_of(cat(NODE_OPEN, base, `,"text":"x"}`))))
	testing.expect(t, !accepted(plan_of(cat(NODE_OPEN, base, `,"agentSandbox":"read-only"}`))))
	testing.expect(t, !accepted(plan_of(node_of(base), "noko-plan-1")))
	testing.expect(t, !accepted(plan_of(node_of(base), "noko-local-v1")))
	testing.expect(t, !accepted(plan_of(`{"id":"c","kind":"container"}`)))
	testing.expect(t, !accepted(plan_of(`{"id":"c","kind":"literal","text":"a","container":{"command":["wc"],"output":"stdout"}}`)))
}

@(test)
container_views_hold_the_plan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// A command node before the container node: both use the flat tables.
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"s","parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"k","kind":"command","command":{"argv":["/bin/echo","one"],"output":"stdout","env":[{"name":"X","value":"1"}]}},{"id":"c","kind":"container","container":{"command":["sh","-c",{"param":"p"}],"output":"report","profile":"tools","image":"tools:2","env":[{"name":"K","secret":"V"},{"name":"L","value":"w"}],"cwd":"/src","workspace":{"mode":"ephemeral"},"resources":{"cpuMax":2},"timeoutMs":9,"accept":"any","repeatable":true}}],"steps":[{"id":"s","nodeId":"s"},{"id":"k","nodeId":"k"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"k"}},{"fromStepId":"k","target":{"kind":"local","toStepId":"c"}}]}`
	bindings := [?]Binding{{name = "p", value = "bound"}}
	plan, d := compile(transmute([]u8)source, bindings[:], context.allocator)
	testing.expect(t, d.code == .None)
	defer release(&plan)
	testing.expect_value(t, admit(&plan, {roles = {.Compute}, command = true}).code, Code.Denied)
	testing.expect_value(t, admit(&plan, {roles = {.Compute}, command = true, kinds = {.Container}}).code, Code.None)
	view, ok := container(&plan, 2)
	testing.expect(t, ok)
	testing.expect_value(t, view, Container_View{profile = "tools", image = "tools:2", cwd = "/src", workspace = "/workspace",
		args = 3, env = 2, cpus = 2, memory_mib = 512, pids = 128, timeout_ms = 9, output = .Report,
		accept_any = true, repeatable = true})
	first, _ := container_arg(&plan, 2, 0)
	last, _ := container_arg(&plan, 2, 2)
	_, beyond := container_arg(&plan, 2, 3)
	testing.expect(t, first == "sh" && last == "bound" && !beyond)
	secret, _ := container_env(&plan, 2, 0)
	literal, _ := container_env(&plan, 2, 1)
	testing.expect(t, secret.is_secret && secret.name == "K" && secret.secret == "V" && secret.value == "")
	testing.expect(t, !literal.is_secret && literal.name == "L" && literal.value == "w")
	other, _ := command_arg(&plan, 1, 1)
	testing.expect_value(t, other, "one")
	_, not_container := container(&plan, 1)
	testing.expect(t, !not_container)

	defaults, e := compiled(plan_of(node_of(`{"command":["wc"],"output":"stdout","workspace":{"mode":"ephemeral","mountPath":"/w"}}`)))
	testing.expect(t, e.code == .None)
	defer release(&defaults)
	plain, _ := container(&defaults, 1)
	testing.expect_value(t, plain, Container_View{workspace = "/w", args = 1, cpus = 1, memory_mib = 512, pids = 128,
		timeout_ms = 300000, output = .Stdout})
}
