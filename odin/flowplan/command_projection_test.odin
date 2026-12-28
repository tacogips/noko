#+test
package flowplan

import "core:strings"
import "core:testing"

@(private = "file")
projection_plan :: proc(schema: string, argv := `["/bin/echo"]`, parameters := "", output := "stdout", accept := "") -> string {
	return strings.concatenate({
		`{"format":"noko-plan-2","id":"t","entryStepId":"s",`, parameters,
		`"nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"c","kind":"command","command":{"stdoutSchema":`,
		schema, `,"argv":`, argv, `,"output":"`, output, `"`, accept,
		`}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`,
	}, context.temp_allocator)
}

@(test)
command_schema_literals_and_adjacent_references :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schemas := [?]string{
		`{"type": "object","properties":{"param":{"type":"string"}}}`,
		`{"type":"object","const":{"param":"x"}}`,
		`{"type":"object","properties":{"param":{"type":"string"}},"required":["param"],"const":{"param":"x"}}`,
	}
	for schema in schemas {
		source := transmute([]u8)projection_plan(schema)
		p, d := compile(source, nil, context.allocator)
		if !testing.expect_value(t, d.code, Code.None) {continue}
		defer release(&p)
		for &c in source {c = '?'}
		got, ok := command_stdout_schema(&p, 1)
		testing.expect(t, ok && got == schema)
		testing.expect_value(t, admit(&p, {roles = {.Compute}, command = true}).code, Code.None)
		testing.expect_value(t, admit(&p, {roles = {.Compute}}).code, Code.Denied)
		_, wrong := command_stdout_schema(&p, 0)
		testing.expect(t, !wrong)
	}
	argv :: `["/bin/echo",{"param":"x"}]`
	src := projection_plan(schemas[2], argv)
	_, absent := compile(transmute([]u8)src, nil, context.allocator)
	testing.expect_value(t, absent.code, Code.Missing_Parameter)
	testing.expect(t, int(absent.at.offset) >= strings.index(src, argv))
	declared := projection_plan(schemas[2], argv, `"parameters":[{"name":"x","type":"text"}],`)
	p, d := compile(transmute([]u8)declared, {{name = "x", value = "bound value"}}, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&p)
	arg, ok := command_arg(&p, 1, 1)
	testing.expect(t, ok && arg == "bound value")
	schema, present := command_stdout_schema(&p, 1)
	testing.expect(t, present && schema == schemas[2])
}

@(test)
command_schema_bounds_and_dialect :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	prefix :: `{"type":"object","title":"`
	suffix :: `","properties":{}}`
	for extra in 0 ..= 1 {
		annotation := strings.repeat("a", 65536-len(prefix)-len(suffix)+extra, context.temp_allocator)
		// Raw whitespace does not count towards the compact byte bound.
		schema := strings.concatenate({"{  ", prefix[1:], annotation, suffix}, context.temp_allocator)
		p, d := compile(transmute([]u8)projection_plan(schema), nil, context.allocator)
		testing.expect_value(t, d.code, Code.None if extra == 0 else Code.Invalid_Value)
		release(&p)
	}
	for schema in ([?]string{
		`[]`, `{"type":["object"]}`, `{"type":"string"}`, `{"type":"object","title":0}`,
		`{"type":"object","\u0074ype":"object"}`, `{"type":"object","const":{"param":1,"\u0070aram":2}}`,
		`{"type":"object","properties":{"x":{"pattern":"."}}}`, `{"type":"object","properties":{"x":[]}}`,
		`{"type":"object","properties":{"x":{"type":["number","bad"]}}}`,
		`{"type":"object","properties":{"x":{"items":true}}}`, `{"type":"object","additionalProperties":[]}`,
		`{"type":"object","required":[""]}`, `{"type":"object","enum":[]}`, `{"type":"object","const":[]}`,
		`{"type":"object","enum":[null]}`, `{"type":"object","anyOf":[{"type":"integer"}]}`,
		`{"type":"object","additionalProperties":false,"required":["absent"]}`,
		`{"type":"object","properties":{"x":{"minLength":1.0}}}`,
		`{"type":"object","properties":{"x":{"minItems":-1}}}`,
		`{"type":"object","properties":{"x":{"minimum":9007199254740993,"maximum":9007199254740992}}}`,
		`{"type":"object","properties":{"x":{"uniqueItems":0}}}`,
		`{"type":"object","oneOf":[]}`, `{"type":"object","allOf":[true]}`,
	}) {
		p, d := compile(transmute([]u8)projection_plan(schema), nil, context.allocator)
		testing.expectf(t, d.code != .None, "accepted %s", schema)
		release(&p)
	}
	for output in ([?]string{"status", "report", "stdout"}) {
		accept := `,"accept":"any"` if output == "stdout" else ""
		src := projection_plan(`{"type":"object"}`, output = output, accept = accept)
		p, d := compile(transmute([]u8)src, nil, context.allocator)
		testing.expect_value(t, d.code, Code.Invalid_Value)
		release(&p)
	}
}
