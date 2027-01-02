#+test
package flowcore

// Durable question declaration: closed grammar, every boundary and the
// guarantee that the standalone compiler never accepts the extension.

import "core:strings"
import "core:testing"

@(private)
question_plan :: proc(decl: string, worker_kind := "agent") -> string {
	return strings.concatenate({
		`{"format":"noko-local-v1","id":"q","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"w","kind":"`,
		worker_kind,
		`"},{"id":"cp","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"cp"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":`,
		decl,
		`}}]}`,
	}, context.temp_allocator)
}

@(private)
prompt_decl :: proc(prompt: string) -> string {
	return strings.concatenate({
		`{"items":["a","b"],"concurrency":1,"question":{"item":0,"prompt":"`, prompt, `","response":"boolean"}}`,
	}, context.temp_allocator)
}

@(private)
OK_DECL :: `{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}`

@(private)
durable_code :: proc(src: string) -> Code {
	p, code := plan_compile_durable(transmute([]u8)src, context.allocator)
	plan_release(&p)
	return code
}

@(private)
standalone_code :: proc(src: string) -> Code {
	p, code := plan_compile(transmute([]u8)src, context.allocator)
	plan_release(&p)
	return code
}

@(test)
test_question_accepts_only_the_durable_compiler :: proc(t: ^testing.T) {
	src := question_plan(OK_DECL)
	testing.expect_value(t, durable_code(src), Code.None)
	testing.expect_value(t, standalone_code(src), Code.Invalid_Plan)
	p, code := plan_compile_durable(transmute([]u8)src, context.allocator)
	testing.expect_value(t, code, Code.None)
	if p == nil {return}
	defer plan_release(&p)
	source, _ := find_step(p, "start")
	item, prompt, ok := plan_question(p, source)
	testing.expect(t, ok && item == 1 && prompt == "Publish result?")
	worker, _ := find_step(p, "each")
	testing.expect(t, plan_question_applies(p, source, worker, 1, 1))
	testing.expect(t, !plan_question_applies(p, source, worker, 1, 0))
	testing.expect(t, !plan_question_applies(p, source, worker, 0, 1))
	testing.expect(t, !plan_question_applies(p, source, source, 1, 1))
	// A plan without the member is byte-for-byte the legacy plan.
	plain := question_plan(`{"items":["a","b"],"concurrency":1}`)
	testing.expect_value(t, durable_code(plain), Code.None)
	testing.expect_value(t, standalone_code(plain), Code.None)
}

@(test)
test_question_rejects_every_unsupported_form :: proc(t: ^testing.T) {
	long_prompt := strings.repeat("x", 129, context.temp_allocator)
	max_prompt := strings.repeat("x", 128, context.temp_allocator)
	testing.expect_value(t, durable_code(question_plan(prompt_decl(max_prompt))), Code.None)
	bad := [?]string{
		// Item range and token shape.
		`{"items":["a","b"],"concurrency":1,"question":{"item":2,"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":-1,"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":01,"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1.0,"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":"1","prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":100,"prompt":"p","response":"boolean"}}`,
		// Prompt rules.
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"   ","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"tab\there","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"café","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":1,"response":"boolean"}}`,
		// Response type.
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":"string"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":"Boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":true}}`,
		// Missing, extra and duplicate members.
		`{"items":["a","b"],"concurrency":1,"question":{"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":"boolean","extra":1}}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"item":0,"prompt":"p","response":"boolean"}}`,
		`{"items":["a","b"],"concurrency":1,"question":{}}`,
		`{"items":["a","b"],"concurrency":1,"question":null}`,
		`{"items":["a","b"],"concurrency":1,"question":[]}`,
		`{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":"boolean"},"question":{"item":0,"prompt":"p","response":"boolean"}}`,
		// Parallel waits are not supported.
		`{"items":["a","b"],"concurrency":2,"question":{"item":1,"prompt":"p","response":"boolean"}}`,
	}
	for decl, i in bad {
		testing.expectf(t, durable_code(question_plan(decl)) != .None, "bad declaration %d", i)
		testing.expectf(t, standalone_code(question_plan(decl)) != .None, "standalone bad declaration %d", i)
	}
	testing.expect_value(t, durable_code(question_plan(prompt_decl(long_prompt))), Code.Invalid_Plan)
	// The worker must be an agent step.
	testing.expect_value(t, durable_code(question_plan(OK_DECL, "pass")), Code.Invalid_Plan)
	testing.expect_value(t, durable_code(question_plan(OK_DECL, "literal")), Code.Invalid_Plan)
}

@(test)
test_question_rejects_multiple_declarations_and_other_targets :: proc(t: ^testing.T) {
	two := `{"format":"noko-local-v1","id":"q","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"w","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"mid","nodeId":"cp"},{"id":"each","nodeId":"w"},{"id":"each2","nodeId":"w"},{"id":"end","nodeId":"cp"},{"id":"end2","nodeId":"cp"}],
"transitions":[
{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["a","b"],"concurrency":1,"question":{"item":0,"prompt":"p","response":"boolean"}}}},
{"fromStepId":"end","target":{"kind":"fanout","targetStepId":"each2","joinStepId":"end2",
"fanoutDecl":{"items":["a","b"],"concurrency":1,"question":{"item":1,"prompt":"p","response":"boolean"}}}}]}`
	testing.expect_value(t, durable_code(two), Code.Invalid_Plan)
	local := `{"format":"noko-local-v1","id":"q","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"end",
"fanoutDecl":{"items":["a"],"concurrency":1,"question":{"item":0,"prompt":"p","response":"boolean"}}}}]}`
	testing.expect_value(t, durable_code(local), Code.Invalid_Plan)
}
