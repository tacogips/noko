#+test
#+build darwin
package runhost

import "core:testing"
import fpl "../flowplan"

@(test)
command_projection_slot_reuse_rebinds_schema :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"t","entryStepId":"s",
		"nodes":[{"id":"s","kind":"literal","text":"x"},
		{"id":"first","kind":"command","command":{"argv":["/bin/echo"],"output":"stdout","stdoutSchema":{"type":"object","properties":{"a":{"type":"integer"}}}}},
		{"id":"plain","kind":"command","command":{"argv":["/bin/echo"],"output":"stdout"}},
		{"id":"last","kind":"command","command":{"argv":["/bin/echo"],"output":"stdout","stdoutSchema":{"type":"object","properties":{"b":{"type":"string"}}}}}],
		"steps":[{"id":"s","nodeId":"s"},{"id":"first","nodeId":"first"},{"id":"plain","nodeId":"plain"},{"id":"last","nodeId":"last"}],
		"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"first"}},
		{"fromStepId":"first","target":{"kind":"local","toStepId":"plain"}},
		{"fromStepId":"plain","target":{"kind":"local","toStepId":"last"}}]}`
	handle, d := fpl.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect_value(t, d.code, fpl.Code.None) {return}
	defer fpl.release(&handle)
	session, err := new(Session, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer free(session, context.allocator)
	session.a = context.allocator
	session.req.command_dir = "/never-opened"
	session.admitted.has, session.admitted.handle = true, handle
	defer command_release(session)
	if !testing.expect(t, command_prepare(session, 0, 1) && command_prepare(session, 1, 3)) {return}
	first, last := session.command.slots[0], session.command.slots[1]
	testing.expect_value(t, first.schema, `{"type":"object","properties":{"a":{"type":"integer"}}}`)
	testing.expect_value(t, last.schema, `{"type":"object","properties":{"b":{"type":"string"}}}`)
	if !testing.expect(t, command_prepare(session, 0, 2)) {return}
	testing.expect(t, session.command.slots[0] == first && first.schema == "")
	testing.expect_value(t, last.schema, `{"type":"object","properties":{"b":{"type":"string"}}}`)
	if !testing.expect(t, command_prepare(session, 0, 3)) {return}
	testing.expect(t, raw_data(first.schema) == raw_data(last.schema))
}
