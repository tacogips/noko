#+test
package flowplan

import "core:fmt"
import "core:mem"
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

@(private = "file")
tracking_source :: proc(command: string, ownership := `,"writeOwnership":{"mode":"shared-workspace"}`) -> string {
	return strings.concatenate({
		`{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"[{\"paths\":[\"x\"]}]"},{"id":"w","kind":"command","command":`,
		command, `},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":""`,
		ownership, `}}}]}`,
	}, context.temp_allocator)
}

@(test)
change_observation_bounds :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for limit in ([?]string{"","0","1","10000","10001","-1","1.0","1e0","18446744073709551616"}) {
		opt := "" if limit == "" else strings.concatenate({
			`,"changeTracking":{"rootIdentity":"1:2","pathsFrom":"/paths","observationInlineLimit":`, limit, "}",
		}, context.temp_allocator)
		cmd := strings.concatenate({`{"argv":["/usr/bin/true"],"output":"report"`, opt, "}"}, context.temp_allocator)
		src := tracking_source(cmd)
		plan, d := compile(transmute([]u8)src, nil, context.allocator)
		wanted := limit == "" || limit == "0" || limit == "1" || limit == "10000"
		testing.expectf(t, (d.code == .None) == wanted, "change_observation_bounds: limit=%s got %v", limit, d.code)
		if d.code != .None {continue}
		tracking, present := command_change_tracking(&plan, 1)
		binding, bound := command_change_binding(&plan, 1)
		testing.expect(t, present == (limit != "") && bound == present)
		if present {
			want: u32 = 1
			if limit == "0" {want = 0}
			if limit == "10000" {want = 10000}
			testing.expect_value(t, tracking.observation_inline_limit, want)
			testing.expect(t, tracking.paths_from == "/paths" && tracking.root_identity == {1,2})
			testing.expect(t, binding == {0,1,0})
		}
		release(&plan)
	}
}

@(test)
change_observation_requires_explicit_shared_worker :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cmd :: `{"argv":["/usr/bin/true"],"output":"status","changeTracking":{"rootIdentity":"18446744073709551615:2","pathsFrom":""}}`
	for src in ([?]string{source_of(cmd), tracking_source(cmd, "")}) {
		plan, d := compile(transmute([]u8)src, nil, context.allocator)
		if !testing.expect_value(t, d.code, Code.None) {continue}
		tracking, present := command_change_tracking(&plan, 1)
		testing.expect(t, present && tracking.observation_inline_limit == 1)
		_, bound := command_change_binding(&plan, 1)
		testing.expect(t, !bound)
		release(&plan)
	}
	for tracking in ([?]string{
		`{"rootIdentity":"01:2","pathsFrom":""}`,
		`{"rootIdentity":"1:0","pathsFrom":""}`,
		`{"rootIdentity":"18446744073709551616:2","pathsFrom":""}`,
		`{"rootIdentity":"1:2","pathsFrom":"a"}`,
		`{"rootIdentity":"1:2","pathsFrom":"/~2"}`,
		`{"rootIdentity":"1:2","pathsFrom":[]}`,
		`{"rootIdentity":"1:2","pathsFrom":"","pathsFrom":"/x"}`,
		`{"rootIdentity":"1:2","pathsFrom":"","extra":0}`,
	}) {
		declaration := strings.concatenate({`{"argv":["/usr/bin/true"],"output":"status","changeTracking":`, tracking, "}"}, context.temp_allocator)
		testing.expectf(t, !accepted(declaration), "accepted changeTracking %s", tracking)
	}
}

@(test)
change_observation_pointer_uses_raw_items :: proc(t: ^testing.T) {
	Row :: struct {raw, pointer: string, accepts: bool}
	for entry in ([?]Row{
		{`{"a/b":{"~key":[["z","a"]]}}`, "/a~1b/~0key/0", true},
		{`["z","a"]`, "", true},
		{`{"a":[["z","a"]]}`, "/a/00", false},
		{`{"a":[["z","a"]]}`, "/a/-", false},
		{`{"a":["x"],"\u0061":["y"]}`, "/a", false},
		{`"{\"a\":[\"x\"]}"`, "/a", false},
		{`["a","a-b","a/b"]`, "", false},
		{`["a","\u0061"]`, "", false},
		{`["a",null]`, "", false},
		{`["a\\b"]`, "", false},
	}) {
		buf: [1024]u8
		paths: [MAX_CHANGE_PATHS_PER_ITEM]string
		n, _, accepted := change_item_paths(transmute([]u8)entry.raw,entry.pointer,buf[:],&paths)
		testing.expectf(t, accepted == entry.accepts, "raw=%s path=%s", entry.raw,entry.pointer)
		if accepted {testing.expect(t, n == 2 && paths[0] == "a" && paths[1] == "z")}
	}
	bad :: `{"a":["x"],"\u0061":["y"]}`
	testing.expect(t,!change_source_pointer(transmute([]u8)string(bad),"/a",context.allocator))
}

@(test)
change_observation_fields_are_pinned :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Row :: struct {root, pointer, limit: string}
	rows := [?]Row{{"1:2","/paths","1"},{"1:3","/paths","1"},{"1:2","/other","1"},{"1:2","/paths","0"}}
	original: Summary
	for row,i in rows {
		cmd := strings.concatenate({`{"argv":["/usr/bin/true"],"output":"status","changeTracking":{"rootIdentity":"`,
			row.root,`","pathsFrom":"`,row.pointer,`","observationInlineLimit":`,row.limit,"}}"},context.temp_allocator)
		source := tracking_source(cmd)
		p,d := compile(transmute([]u8)source,nil,context.allocator)
		if !testing.expect_value(t,d.code,Code.None) {continue}
		identity,_ := summary(&p)
		if i == 0 {original = identity}
		else {testing.expect(t,identity.revision != original.revision && identity.instance != original.instance)}
		release(&p)
	}
}

@(test)
change_selection_releases_each_failed_allocation :: proc(t: ^testing.T) {
	Failure :: struct {base: mem.Allocator, count, at: int}
	allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
		old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		f := (^Failure)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			f.count += 1
			if f.count == f.at {return nil,.Out_Of_Memory}
		}
		return f.base.procedure(f.base.data,mode,size,alignment,old,old_size,loc)
	}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker,context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	text :: `{"items":[{"paths":["x"]}]}`
	for fail_at in 1 ..= 3 {
		f := Failure{base = mem.tracking_allocator(&tracker),at = fail_at}
		valid := change_source_pointer(transmute([]u8)string(text),"/items",{allocate,&f})
		testing.expect_value(t,valid,fail_at == 3)
		testing.expect_value(t,len(tracker.allocation_map),0)
	}
}

@(test)
change_relative_path_uses_inclusive_ceiling :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	first := strings.repeat("x/",15,context.temp_allocator)
	path := strings.concatenate({first,strings.repeat("x",MAX_COMMAND_PATH-len(first),context.temp_allocator)},context.temp_allocator)
	testing.expect(t,change_relative_path(path) && !change_relative_path(strings.concatenate({path,"x"},context.temp_allocator)))
	testing.expect(t,!change_relative_path(strings.concatenate({strings.repeat("x/",16,context.temp_allocator),"x"},context.temp_allocator)))
}
