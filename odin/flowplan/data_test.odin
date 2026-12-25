#+test
package flowplan

import "core:strings"
import "core:testing"

// A literal entry feeding one node "n" of the given kind.
@(private = "file")
source_of :: proc(node: string, format := "noko-plan-2") -> string {
	return strings.concatenate({`{"format":"`, format, `","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"n",`,
		node, `}],"steps":[{"id":"s","nodeId":"s"},{"id":"n","nodeId":"n"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"n"}}]}`}, context.temp_allocator)
}

@(private = "file")
code_of :: proc(source: string, kinds: bit_set[Node_Kind; u16] = {.Sleep, .Data}) -> Code {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return d.code}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, kinds = kinds}).code
}

@(private = "file")
SLEEP :: `"kind":"sleep","sleep":{"durationMs":5}`
@(private = "file")
DATA :: `"kind":"data","data":{"op":"noko/json-compose","config":{"payload":{}}}`

@(test)
both_kinds_exist_only_in_the_second_format :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for node in ([?]string{SLEEP, DATA}) {
		testing.expect_value(t, code_of(source_of(node)), Code.None)
		testing.expect(t, code_of(source_of(node, "noko-plan-1")) != .None)
		testing.expect(t, code_of(source_of(node, "noko-local-v1")) != .None)
		// A profile without the kind denies it.
		testing.expect_value(t, code_of(source_of(node), {}), Code.Denied)
	}
	testing.expect_value(t, code_of(source_of(SLEEP), {.Data}), Code.Denied)
	testing.expect_value(t, code_of(source_of(DATA), {.Sleep}), Code.Denied)
}

@(test)
every_wrong_member_is_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	bad := [?]string{
		`"kind":"sleep"`,
		`"kind":"sleep","sleep":{}`,
		`"kind":"sleep","sleep":{"durationMs":0}`,
		`"kind":"sleep","sleep":{"durationMs":86399001}`,
		`"kind":"sleep","sleep":{"durationMs":1,"extra":1}`,
		`"kind":"sleep","sleep":{"durationMs":"1"}`,
		SLEEP + `,"text":"x"`,
		SLEEP + `,"agentSandbox":"read-only"`,
		`"kind":"data"`,
		`"kind":"data","data":{"op":"noko/json-compose"}`,
		`"kind":"data","data":{"config":{}}`,
		`"kind":"data","data":{"op":"noko/none","config":{}}`,
		`"kind":"data","data":{"op":"noko/json-compose","config":[]}`,
		`"kind":"data","data":{"op":"noko/json-compose","config":{"payload":{}},"inputAs":"xml"}`,
		`"kind":"data","data":{"op":"noko/json-compose","config":{"payload":{}},"extra":1}`,
		`"kind":"data","data":{"op":"noko/json-compose","config":{"paylod":{}}}`,
		DATA + `,"text":"x"`,
		`"kind":"literal","text":"x",` + `"data":{"op":"noko/json-compose","config":{"payload":{}}}`,
	}
	for node in bad {
		testing.expectf(t, code_of(source_of(node)) != .None, "accepted: %s", node)
	}
	testing.expect_value(t, code_of(source_of(`"kind":"sleep","sleep":{"durationMs":86399000}`)), Code.None)
	testing.expect_value(t, code_of(source_of(`"kind":"data","data":{"op":"noko/json-compose","config":{"payload":{}},"inputAs":"text"}`)), Code.None)
}

@(test)
a_config_diagnostic_never_holds_a_key :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	source := source_of(`"kind":"data","data":{"op":"noko/json-compose","config":{"canarykey":1}}`)
	_, d := compile(transmute([]u8)source, nil, context.allocator)
	testing.expect_value(t, d.code, Code.Invalid_Value)
	text: [8192]u8
	n, ok := format_diagnostic(d, text[:])
	testing.expect(t, ok && !strings.contains(string(text[:n]), "canarykey"))
}

@(test)
gather_must_be_the_join_of_a_batch_step :: proc(t: ^testing.T) {
	gather :: `"kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"b"}}`
	// Not a join at all.
	testing.expect_value(t, code_of(source_of(gather)), Code.Role_Conflict)
	PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"b",SOURCE},{"id":"w","kind":"pass"},{"id":"j",JOIN}],"steps":[{"id":"s","nodeId":"s"},{"id":"b","nodeId":"b"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["[1]"],"concurrency":1}}}]}`
	batch :: `"kind":"data","data":{"op":"noko/array-batch","config":{"items":[]}}`
	plan_of :: proc(source_node, join_node: string) -> string {
		a, _ := strings.replace(PLAN, "SOURCE", source_node, 1, context.temp_allocator)
		b, _ := strings.replace(a, "JOIN", join_node, 1, context.temp_allocator)
		return b
	}
	defer free_all(context.temp_allocator)
	testing.expect_value(t, code_of(plan_of(batch, gather)), Code.None)
	testing.expect_value(t, code_of(plan_of(DATA, gather)), Code.Role_Conflict)
	testing.expect_value(t, code_of(plan_of(`"kind":"pass"`, gather)), Code.Role_Conflict)
}
