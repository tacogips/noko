#+test
package flowplan

import "core:strings"
import "core:testing"

// A literal entry that fans out to worker "w" and joins at the pass "j".
@(private = "file")
dynamic_source :: proc(decl: string, worker := `"kind":"pass"`, format := "noko-plan-2") -> string {
	return strings.concatenate({`{"format":"`, format,
		`","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"w",`, worker,
		`},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":`,
		decl, `}}]}`}, context.temp_allocator)
}

@(private = "file")
compiled_code :: proc(source: string) -> Code {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code == .None {release(&plan)}
	return d.code
}

@(test)
items_from_is_a_plan_two_member :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := dynamic_source(`{"itemsFrom":"/files"}`)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&plan)
	e, ok := edge(&plan, 0)
	testing.expect(t, ok && e.wave && e.dynamic_items && e.items == 0)
	testing.expect_value(t, e.concurrency, u32(1))
	from, known := items_source(&plan, 0)
	testing.expect(t, known && from.dynamic_items)
	testing.expect_value(t, from.pointer, "/files")

	// The same member does not exist in the older formats.
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"/a"}`, format = "noko-plan-1")) != .None)
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"/a"}`, format = "noko-local-v1")) != .None)
	for extra in ([?]string{`"items":["x"]`, `"window":true`, `"question":{}`}) {
		decl := strings.concatenate({`{"itemsFrom":"/a",`, extra, `}`}, context.temp_allocator)
		testing.expectf(t, compiled_code(dynamic_source(decl)) != .None, "accepted with %s", extra)
	}
	testing.expect_value(t, compiled_code(dynamic_source(`{"itemsFrom":"/a","concurrency":2}`)), Code.None)
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"/a","concurrency":0}`)) != .None)
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"/a","concurrency":3}`)) != .None)
}

@(test)
a_question_and_a_dynamic_edge_never_share_a_plan :: proc(t: ^testing.T) {
	PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"a","nodeId":"a"},{"id":"j","nodeId":"p"},{"id":"w","nodeId":"p"},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"a","joinStepId":"j","fanoutDecl":{"items":["x"],"concurrency":1,"question":{"id":"q","item":0,"prompt":"ok?","response":"boolean","required":true}}}},{"fromStepId":"j","target":{"kind":"fanout","targetStepId":"w","joinStepId":"end","fanoutDecl":{"itemsFrom":""}}}]}`
	testing.expect_value(t, compiled_code(PLAN), Code.Unsupported)
}

@(test)
item_pointers_are_checked_at_compile_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	of :: proc(pointer: string) -> string {
		return dynamic_source(strings.concatenate({`{"itemsFrom":"`, pointer, `"}`}, context.temp_allocator))
	}
	longest := strings.concatenate({"/", strings.repeat("a", 1023, context.temp_allocator)}, context.temp_allocator)
	for good in ([?]string{"", "/a~0b~1c", longest, strings.repeat("/", 64, context.temp_allocator)}) {
		testing.expectf(t, compiled_code(of(good)) == .None, "refused: %d bytes", len(good))
	}
	over := strings.concatenate({longest, "a"}, context.temp_allocator)
	for bad in ([?]string{"a", "/a~", "/a~2", over, strings.repeat("/", 65, context.temp_allocator), `/a\u0000`}) {
		testing.expectf(t, compiled_code(of(bad)) == .Invalid_Value, "accepted: %d bytes", len(bad))
	}
	testing.expect_value(t, compiled_code(dynamic_source(`{"itemsFrom":5}`)), Code.Wrong_Type)
	testing.expect_value(t, compiled_code(dynamic_source(`{"itemsFrom":{"param":"p"}}`)), Code.Wrong_Type)
}

@(test)
two_writers_need_a_shared_workspace :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Worker :: struct {node: string, writes: bool}
	workers := [?]Worker{
		{`"kind":"pass"`, false},
		{`"kind":"agent","agentSandbox":"read-only"`, false},
		{`"kind":"command","command":{"argv":["/usr/bin/true"],"output":"status"}`, true},
		{`"kind":"agent"`, true}, // the default level is danger-full-access
		{`"kind":"agent","agentSandbox":"workspace-write"`, true},
	}
	// Every cell of the table: ownership none, read-only, shared-workspace.
	owners := [?]string{"", `,"writeOwnership":{"mode":"read-only"}`, `,"writeOwnership":{"mode":"shared-workspace"}`}
	for w in workers {
		for owner, o in owners {
			for conc in ([?]string{"1", "2"}) {
				decl := strings.concatenate({`{"itemsFrom":"","concurrency":`, conc, owner, `}`}, context.temp_allocator)
				refused := w.writes && (o == 1 || o == 0 && conc == "2")
				want := Code.Invalid_Policy if refused else Code.None
				testing.expectf(t, compiled_code(dynamic_source(decl, w.node)) == want, "%s %s", w.node, decl)
			}
		}
	}
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"","writeOwnership":{"mode":"isolated-workspace"}}`)) != .None)
	testing.expect(t, compiled_code(dynamic_source(`{"itemsFrom":"","writeOwnership":{}}`)) != .None)

	// A silent derived record keeps the read-only level of its base.
	INHERITED :: `{"format":"noko-plan-2","id":"root","extends":"base","nodes":[{"id":"w","kind":"agent"}],"bases":[{"id":"base","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"w","kind":"agent","agentSandbox":"read-only"},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"","concurrency":2}}}]}]}`
	testing.expect_value(t, compiled_code(INHERITED), Code.None)
}

@(test)
dynamic_items_need_their_capability :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := dynamic_source(`{"itemsFrom":""}`)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&plan)
	denied := admit(&plan, {roles = {.Compute}})
	testing.expect(t, denied.code == .Denied && denied.denial == .Dynamic_Items)
	testing.expect_value(t, admit(&plan, {roles = {.Compute}, dynamic_items = true}).code, Code.None)

	fixed := dynamic_source(`{"items":["a"],"concurrency":1}`)
	static_plan, sd := compile(transmute([]u8)fixed, nil, context.allocator)
	if !testing.expect_value(t, sd.code, Code.None) {return}
	defer release(&static_plan)
	testing.expect_value(t, admit(&static_plan, {roles = {.Compute}}).code, Code.None)
}

// Both writer rules of a plan apply: check_dynamic for the fan-out and
// check_git for the git step (docs/migration/noko-step-union.md section 6).
@(test)
step_writers_follow_the_fanout_rules :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	PLUGIN :: `"kind":"plugin","plugin":{"id":"send"}`
	WRITE :: `"kind":"records","records":{"op":"noko/kv-set","config":{"key":"k","value":"v"}}`
	READ :: `"kind":"records","records":{"op":"noko/kv-get","config":{"key":"k"}}`
	GIT :: `"kind":"git","git":{"op":"noko/git-commit","config":{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":["a"]}}`
	two := `{"itemsFrom":"","concurrency":2}`
	one := `{"itemsFrom":"","concurrency":1}`
	shared := `{"itemsFrom":"","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}}`
	read_only := `{"itemsFrom":"","concurrency":1,"writeOwnership":{"mode":"read-only"}}`
	testing.expect_value(t, compiled_code(dynamic_source(two, PLUGIN)), Code.Invalid_Policy)
	testing.expect_value(t, compiled_code(dynamic_source(one, PLUGIN)), Code.None)
	testing.expect_value(t, compiled_code(dynamic_source(shared, PLUGIN)), Code.None)
	testing.expect_value(t, compiled_code(dynamic_source(read_only, PLUGIN)), Code.Invalid_Policy)
	testing.expect_value(t, compiled_code(dynamic_source(read_only, WRITE)), Code.Invalid_Policy)
	testing.expect_value(t, compiled_code(dynamic_source(two, WRITE)), Code.None)
	testing.expect_value(t, compiled_code(dynamic_source(read_only, READ)), Code.None)
	testing.expect_value(t, compiled_code(dynamic_source(one, GIT)), Code.Role_Conflict)

	// One plan with a plugin fan-out and a git step after its join: the git
	// rule passes there and the fan-out rule still refuses.
	both, _ := strings.replace(dynamic_source(two, PLUGIN), `{"id":"j","kind":"pass"}`, `{"id":"j",` + GIT + `}`, 1, context.temp_allocator)
	testing.expect_value(t, compiled_code(both), Code.Invalid_Policy)
	held, _ := strings.replace(dynamic_source(shared, PLUGIN), `{"id":"j","kind":"pass"}`, `{"id":"j",` + GIT + `}`, 1, context.temp_allocator)
	testing.expect_value(t, compiled_code(held), Code.None)
}

@(test)
dependency_declarations_are_closed_and_owned :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	DEPS :: `"dependencies":{"branchIdFrom":"","dependsOnFrom":"/deps"}`
	for policy in ([?]string{"", "fail-fast", "collect-all", "collect-partial"}) {
		member := ""
		if policy != "" {member = strings.concatenate({`,"failurePolicy":"`, policy, `"`}, context.temp_allocator)}
		decl := strings.concatenate({`{"itemsFrom":"/files",`, DEPS, member, "}"}, context.temp_allocator)
		source := dynamic_source(decl)
		p, d := compile(transmute([]u8)source, nil, context.allocator)
		if !testing.expect_value(t, d.code, Code.None) {return}
		defer release(&p)
		copy(transmute([]u8)source, transmute([]u8)decl)
		from, found := items_source(&p, 0)
		testing.expect(t, found && from.dependencies && !from.retry_failed)
		testing.expect_value(t, from.pointer, "/files")
		testing.expect_value(t, from.branch_id_from, "")
		testing.expect_value(t, from.depends_on_from, "/deps")
		want := Failure_Policy.Fail_Fast
		switch policy {
		case "collect-all": want = .Collect_All
		case "collect-partial": want = .Collect_Partial
		}
		testing.expect_value(t, from.failure_policy, want)
	}
	for bad in ([?]string{
		`"dependencies":null`, `"failurePolicy":"collect-all"`, `"retryFailed":false`,
		`"dependencies":{"branchIdFrom":"/id"}`,
		`"dependencies":{"branchIdFrom":"/id","dependsOnFrom":null}`,
		`"dependencies":{"branchIdFrom":"/~3","dependsOnFrom":"/deps"}`,
		`"dependencies":{"branchIdFrom":"/id","branchIdFrom":"/id","dependsOnFrom":"/deps"}`,
		`"dependencies":{"branchIdFrom":"/id","dependsOnFrom":"/deps","completed":[]}`,
		DEPS + `,"failurePolicy":"ignore"`, DEPS + `,"failurePolicy":null`, DEPS + `,"retryFailed":null`,
		DEPS + `,"retryFailed":true`, DEPS + `,"retryFailed":false`,
	}) {
		decl := strings.concatenate({`{"itemsFrom":"",`, bad, "}"}, context.temp_allocator)
		testing.expectf(t, compiled_code(dynamic_source(decl)) != .None, "accepted %s", bad)
	}
	RETRY :: `{"itemsFrom":"",` + DEPS + `,"retryFailed":true}`
	COMMAND :: `"kind":"command","command":{"argv":["/usr/bin/true"],"output":"status","repeatable":true}`
	source := dynamic_source(RETRY, COMMAND)
	p, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&p)
	from, found := items_source(&p, 0)
	testing.expect(t, found && from.retry_failed)
	testing.expect_value(t, admit(&p, {roles = {.Compute}, dynamic_items = true}).code, Code.Denied)
	testing.expect_value(t, admit(&p, {roles = {.Compute}, dynamic_items = true, command = true}).code, Code.None)
	testing.expect(t, compiled_code(dynamic_source(RETRY, COMMAND, "noko-plan-1")) != .None)
	testing.expect(t, compiled_code(dynamic_source(RETRY, COMMAND, "noko-local-v1")) != .None)
}

@(test)
partial_dependency_waves_refuse_positional_gather :: proc(t: ^testing.T) {
	BASE :: `{"format":"noko-plan-2","id":"t","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"s","kind":"data","data":{"op":"noko/array-batch","config":{"items":[{"id":"a"}],"size":1}}},{"id":"w","kind":"pass"},{"id":"j","kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"s"}}}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}},{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"/items","dependencies":{"branchIdFrom":"/id","dependsOnFrom":"/deps"},"failurePolicy":"collect-all"}}}]}`
	defer free_all(context.temp_allocator)
	testing.expect_value(t, compiled_code(BASE), Code.None)
	partial, _ := strings.replace(BASE, "collect-all", "collect-partial", 1, context.temp_allocator)
	testing.expect_value(t, compiled_code(partial), Code.Invalid_Policy)
}
