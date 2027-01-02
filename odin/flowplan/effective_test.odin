#+test
package flowplan

import "core:mem"
import "core:testing"
import lv "../launchvalues"

EFFECTIVE_SOURCE :: `{"format":"noko-plan-1","id":"wf","entryStepId":"first",
"parameters":[{"name":"v","type":"json","default":{"z":false,"a":["雪",null,-1]}}],
"nodes":[{"id":"l","kind":"literal","text":"skip"},{"id":"e","kind":"literal","text":{"param":"v"}}],
"steps":[{"id":"first","nodeId":"l"},{"id":"second","nodeId":"e"}],
"transitions":[{"fromStepId":"first","target":{"kind":"local","toStepId":"second"}}]}`

@(test)
effective_compilation_retains_canonical_values_and_refuses_partial_owners :: proc(t: ^testing.T) {
	bytes := transmute([]u8)string(EFFECTIVE_SOURCE)
	input := Effective_Input{options = {entry = "second", concurrency = 1, deadline_ms = 2000}, host_steps = 256, host_width = 2}
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	plan, d := compile_effective(bytes, &input, a)
	if !testing.expect_value(t, d.code, Code.None) {return}
	sum, ok := summary(&plan)
	testing.expect(t, ok && sum.entry == 1 && sum.max_width == 1 && sum.max_issues == 256)
	payload, payload_diagnostic := literal(&plan, 1)
	testing.expect(t, payload_diagnostic.code == .None && payload == `{"a":["雪",null,-1],"z":false}`)
	release(&plan)
	testing.expect_value(t, audit.live, 0)
	for fail in 1..=audit.attempts {
		injected := Compile_Allocation_Audit{fail_at = fail}
		allocator := mem.Allocator{procedure = compile_audit_allocator, data = &injected}
		failed, why := compile_effective(bytes, &input, allocator)
		testing.expect(t, failed == nil && why.code == .Out_Of_Memory)
		release(&failed)
		testing.expect_value(t, injected.live, 0)
	}

	// Same resolved tree and different presence must remain distinct.
	doc, err := lv.parse(transmute([]u8)string(`{"v":{"a":["雪",null,-1],"z":false}}`), context.allocator)
	defer lv.release(&doc)
	if !testing.expect_value(t, err, lv.Error.None) {return}
	input.options.variables = lv.root(&doc)
	supplied, supplied_diagnostic := compile_effective(bytes, &input, context.allocator)
	defer release(&supplied)
	result, found := summary(&supplied)
	testing.expect(t, supplied_diagnostic.code == .None && found && result.revision == sum.revision && result.instance != sum.instance)

	legacy, legacy_diagnostic := compile(bytes, nil, context.allocator)
	defer release(&legacy)
	testing.expect(t, legacy == nil && legacy_diagnostic.code != .None)
}

@(test)
effective_parameter_defaults_are_literal :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-plan-1","id":"wf","entryStepId":"first",
"parameters":[{"name":"v","type":"json","default":{"param":"undeclared"}}],
"nodes":[{"id":"l","kind":"literal","text":"skip"},{"id":"e","kind":"literal","text":`
	suffix :: `}],
"steps":[{"id":"first","nodeId":"l"},{"id":"second","nodeId":"e"}],
"transitions":[{"fromStepId":"first","target":{"kind":"local","toStepId":"second"}}]}`
	source :: prefix + `{"param":"v"}` + suffix
	bad_operand :: prefix + `{"param":"undeclared"}` + suffix
	input := Effective_Input{options = {entry = "second", deadline_ms = 2000}, host_steps = 256, host_width = 2}

	plan, diagnostic := compile_effective(transmute([]u8)string(source), &input, context.allocator)
	defer release(&plan)
	if !testing.expect_value(t, diagnostic.code, Code.None) {return}
	payload, read_diagnostic := literal(&plan, 1)
	testing.expect_value(t, read_diagnostic.code, Code.None)
	testing.expect_value(t, payload, `{"param":"undeclared"}`)

	refused, refusal := compile_effective(transmute([]u8)string(bad_operand), &input, context.allocator)
	defer release(&refused)
	testing.expect(t, refused == nil)
	testing.expect_value(t, refusal.code, Code.Missing_Parameter)
}

@(test)
launch_values_codec_checks_ownership_number_and_kind_boundaries :: proc(t: ^testing.T) {
	source :: `{"a":[-9223372036854775808,9223372036854775807,-0],"z":"null","b":null}`
	want :: `{"a":[-9223372036854775808,9223372036854775807,0],"b":null,"z":"null"}`
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	doc, error := lv.parse(transmute([]u8)string(source), a)
	if !testing.expect_value(t, error, lv.Error.None) {return}
	root := lv.root(&doc)
	buffer: [len(want)]u8
	w := lv.Writer{buffer = buffer[:]}
	testing.expect(t, lv.write_value(&w, root) && string(buffer[:w.used]) == want)
	testing.expect(t, lv.digest(lv.member(root, "b")) != lv.digest(lv.member(root, "z")))
	testing.expect(t, lv.digest(lv.member(root, "absent")) != lv.digest(lv.member(root, "b")))
	lv.release(&doc)
	testing.expect_value(t, audit.live, 0)
	for fail in 1..=audit.attempts {
		state := Compile_Allocation_Audit{fail_at = fail}
		broken, reason := lv.parse(transmute([]u8)string(source), {procedure = compile_audit_allocator, data = &state})
		testing.expect_value(t, reason, lv.Error.Out_Of_Memory)
		testing.expect_value(t, state.live, 0)
		lv.release(&broken)
	}
	for source in ([?]string{`{"x":{"a":1,"\u0061":2}}`, `-9223372036854775809`, `1.0`, `1e2`, `[true,]`}) {
		bad, reason := lv.parse(transmute([]u8)source, context.allocator)
		testing.expect(t, reason != .None && bad.bytes == nil)
		lv.release(&bad)
	}
}

@(test)
effective_variants_bind_every_authored_operand :: proc(t: ^testing.T) {
	vars, err := lv.parse(transmute([]u8)string(`{"p":"effective"}`),context.allocator)
	defer lv.release(&vars)
	if !testing.expect_value(t,err,lv.Error.None) {return}
	input := Effective_Input{options={variables=lv.root(&vars),deadline_ms=2000},host_steps=256,host_width=2}
	for name in VARIANT_NAMES {
		for member in ([?]string{"prompt","promptTemplate"}) {
			for operand in ([?][2]string{{`"literal"`,"literal"},{`{"param":"p"}`,"effective"}}) {
				source := variant_source(name[1],member,operand[0])
				plan,d := compile_effective(transmute([]u8)source,&input,context.allocator)
				defer release(&plan)
				if !testing.expect_value(t,d.code,Code.None) {continue}
				choice,found := select_prompt_variant(&plan,1,name[0])
				text,ok := variant_prompt(&plan,choice,1,"n")
				testing.expect(t,found && ok && text == operand[1])
			}
			for replaced in ([?]bool{false,true}) {
				source := variant_source(name[1],member,`{"param":"absent"}`,replaced)
				plan,d := compile_effective(transmute([]u8)source,&input,context.allocator)
				defer release(&plan)
				testing.expect(t,plan == nil && d.code == .Missing_Parameter)
				testing.expect_value(t,source[d.at.offset:][:8],`"absent"`)
			}
		}
	}
}
