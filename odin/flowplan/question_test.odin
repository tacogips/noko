#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
NODES :: `"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}]`
@(private = "file")
STEPS :: `"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}]`
@(private = "file")
GOOD :: `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":true}`

@(private = "file")
edges :: proc(question: string, extra := `"concurrency":1`) -> string {
	return strings.concatenate({
		`"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],`,
		extra, `,"question":`, question, `}}}]`,
	}, context.temp_allocator)
}

@(private = "file")
document :: proc(question: string, extra := `"concurrency":1`, format := "noko-plan-1") -> string {
	return strings.concatenate({
		`{"format":"`, format, `","id":"wait","entryStepId":"start",`, NODES, ",", STEPS, ",", edges(question, extra), "}",
	}, context.temp_allocator)
}

@(private = "file")
inherited :: proc(child: string) -> string {
	return strings.concatenate({
		`{"format":"noko-plan-1","id":"wait","extends":"base",`, child,
		`"bases":[{"id":"base","entryStepId":"start",`, NODES, ",", STEPS, ",", edges(GOOD), "}]}",
	}, context.temp_allocator)
}

@(private = "file")
code_of :: proc(source: string) -> Code {
	p, d := compile(transmute([]u8)source, nil, context.allocator)
	release(&p)
	return d.code
}

@(test)
typed_question_publishes_one_checked_record :: proc(t: ^testing.T) {
	for source in ([2]string{document(GOOD), inherited("")}) {
		p, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&p)
		testing.expect_value(t, d.code, Code.None)
		q, status := question(&p)
		testing.expect_value(t, status, Question_Status.Present)
		source_step, _ := find_step(&p, "start")
		worker, _ := find_step(&p, "each")
		join, _ := find_step(&p, "end")
		testing.expect(t, q.source == source_step && q.worker == worker && q.join == join)
		testing.expect(t, q.item == 1 && q.id == "publish" && q.prompt == "Publish result?")
		testing.expect(t, q.response == .Boolean && q.required)
		denied := admit(&p, {roles = {.Compute, .Assistant}})
		testing.expect_value(t, denied.code, Code.Denied)
		granted := admit(&p, {roles = {.Compute, .Assistant}, agent = true})
		testing.expect_value(t, granted.code, Code.None)
	}
}

@(test)
typed_question_shape_is_closed :: proc(t: ^testing.T) {
	bad := [?]string{
		`null`, `[]`, `{}`,
		`{"item":1,"prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean"}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean","required":false}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean","required":null}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean","required":"true"}`,
		`{"id":"q","item":1,"prompt":"p","response":"string","required":true}`,
		`{"id":"q","item":1,"prompt":"p","response":true,"required":true}`,
		`{"id":"q","item":2,"prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":1.0,"prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":-0,"prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":"1","prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":1,"prompt":"  ","response":"boolean","required":true}`,
		`{"id":"q","item":1,"prompt":"tab\there","response":"boolean","required":true}`,
		`{"id":"q","item":1,"prompt":{"param":"x"},"response":"boolean","required":true}`,
		`{"id":".q","item":1,"prompt":"p","response":"boolean","required":true}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean","required":true,"default":true}`,
		`{"id":"q","item":1,"prompt":"p","response":"boolean","required":true,"requir\u0065d":true}`,
	}
	for q, i in bad {
		testing.expectf(t, code_of(document(q)) != .None, "bad question %d", i)
	}
	long := strings.repeat("x", 129, context.temp_allocator)
	max_prompt := strings.repeat("x", 128, context.temp_allocator)
	for prompt, i in ([2]string{max_prompt, long}) {
		q := strings.concatenate({`{"id":"q","item":0,"prompt":"`, prompt, `","response":"boolean","required":true}`}, context.temp_allocator)
		testing.expect_value(t, code_of(document(q)) == .None, i == 0)
	}
	testing.expect(t, code_of(document(GOOD, `"concurrency":2`)) != .None)
	testing.expect(t, code_of(document(GOOD, `"concurrency":1,"window":true`)) != .None)
	testing.expect_value(t, code_of(document(GOOD, format = "noko-local-v1")), Code.Unsupported)
	windowed, d := compile_checked(transmute([]u8)document(GOOD, `"concurrency":1,"window":true`), nil, context.allocator)
	release(&windowed)
	testing.expect(t, d.code != .None)
}

@(test)
inherited_question_cannot_be_weakened :: proc(t: ^testing.T) {
	bad := [?]string{
		`"nodes":[{"id":"ag","kind":"pass"}],`,
		`"nodes":[{"id":"ag","kind":"agent"}],`,
		`"steps":[{"id":"each","nodeId":"ag"}],`,
		`"steps":[{"id":"each","nodeId":"ag","input":{"kind":"constant","value":"true"}}],`,
		`"steps":[{"id":"end","nodeId":"cp"}],`,
	}
	for child, i in bad {
		testing.expectf(t, code_of(inherited(child)) != .None, "downgrade %d", i)
	}
	second := strings.concatenate({edges(GOOD), ","}, context.temp_allocator)
	testing.expect_value(t, code_of(inherited(second)), Code.Count_Limit)
}

@(test)
source_form_is_positive_and_closed :: proc(t: ^testing.T) {
	old := `{"item":1,"prompt":"p","response":"boolean"}`
	form :: proc(source: string) -> Source_Form {
		return source_form(transmute([]u8)source, context.allocator)
	}
	testing.expect_value(t, form(document(old, format = "noko-local-v1")), Source_Form.Old_Wait)
	others := [?]string{
		document(old),
		document(GOOD),
		document(GOOD, format = "noko-local-v1"),
		document(`{"item":1,"prompt":"p"}`, format = "noko-local-v1"),
		document(`{"item":1,"prompt":"p","response":"boolean","item":1}`, format = "noko-local-v1"),
		document(old, `"concurrency":1,"question":null`, format = "noko-local-v1"),
		`{"format":"noko-local-v1"`,
	}
	for source, i in others {
		testing.expectf(t, form(source) == .Other, "not the old form %d", i)
	}
}

@(private = "file")
Budget :: struct {left: int, backing: mem.Allocator}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if b.left == 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
typed_question_survives_every_allocation_failure :: proc(t: ^testing.T) {
	source := document(GOOD)
	for n in 0 ..< 8 {
		budget := Budget{n, context.allocator}
		a := mem.Allocator{budget_proc, &budget}
		p, d := compile(transmute([]u8)source, nil, a)
		testing.expect(t, d.code == .None || d.code == .Out_Of_Memory)
		release(&p)
		form_budget := Budget{n, context.allocator}
		form := source_form(transmute([]u8)source, {budget_proc, &form_budget})
		testing.expect_value(t, form, Source_Form.Out_Of_Memory if n == 0 else Source_Form.Other)
	}
}
