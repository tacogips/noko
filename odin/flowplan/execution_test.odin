#+test
package flowplan

import "core:testing"

@(test)
lean_incoming_projection_boundary :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
	p, d := compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer release(&p)
	incoming: [196634]u8
	projected, problem := project(&p, 1, string(incoming[:196633]))
	testing.expect(t, problem.code == .None && len(projected.first) == 196633 && len(projected.second) == 0)
	_, problem = project(&p, 1, string(incoming[:]))
	testing.expect_value(t, problem.code, .Projection_Limit)
}

@(test)
lean_prefix_boundary_vectors :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"p"}}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
	prefix: [4096]u8
	for &b in prefix {b = 'x'}
	bindings := [1]Binding{{"p", string(prefix[:])}}
	p, d := compile(transmute([]u8)string(source), bindings[:], context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer release(&p)
	incoming: [192538]u8
	projected, problem := project(&p, 1, string(incoming[:4096]))
	testing.expect(t, problem.code == .None && len(projected.first) == 4096 && len(projected.second) == 4096)
	projected, problem = project(&p, 1, string(incoming[:192537]))
	testing.expect(t, problem.code == .None && len(projected.first) == 4096 && len(projected.second) == 192537)
	_, problem = project(&p, 1, string(incoming[:]))
	testing.expect_value(t, problem.code, .Projection_Limit)
}


@(test)
lean_unit_prefix_vector :: proc(t: ^testing.T) {
 source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","parameters":[{"name":"p","type":"text"}],"nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a","input":{"kind":"prefix","value":{"param":"p"}}}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 incoming: [196633]u8
 for c in ([]struct{prefix: string, expected: Code}{{"x", .Projection_Limit}}) {
  p, d := compile(transmute([]u8)string(source), {{"p", c.prefix}}, context.allocator)
  if !testing.expect(t, d.code == .None) {continue}
  projected, problem := project(&p, 1, string(incoming[:]))
  testing.expect_value(t, problem.code, c.expected)
  if c.expected == .None {testing.expect(t, len(projected.first) == 0 && len(projected.second) == len(incoming))}
  release(&p)
 }
}

@(test)
execution_accessors :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"r","entryStepId":"s",
	"nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],
	"steps":[{"id":"s","nodeId":"n"},{"id":"work","nodeId":"a","input":{"kind":"prefix","value":"pre"},"failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],
	"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"end"}}]}`
	p,d := compile(transmute([]u8)source,nil,context.allocator)
	defer release(&p)
	if !testing.expect(t,p != nil && d.code == .None) {return}
	text, problem := literal(&p,0)
	testing.expect(t,text == "seed" && problem.code == .None)
	_, problem = literal(&p,1)
	testing.expect_value(t,problem.code,.Usage)
	projection: Projected_Input
	projection, problem = project(&p,1,"payload")
	testing.expect(t,problem.code == .None && projection.first == "pre" && projection.second == "payload")
	recovered: Recovery
	recovered, problem = recover(&p,1,.Recoverable)
	testing.expect(t,problem.code == .None && recovered.recovered && recovered.text == "fallback")
	recovered, problem = recover(&p,1,.Timed_Out)
	testing.expect(t,problem.code == .None && !recovered.recovered)
	_, problem = item_text(&p,0,0)
	testing.expect_value(t,problem.code,.Usage)
	_, problem = project(&p,99,"")
	testing.expect_value(t,problem.code,.Internal)
}

@(test)
execution_recovery_and_released_handle :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"work","nodeId":"a","failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"end"}}]}`
	p, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect(t, p != nil && d.code == .None) {return}
	causes := [5]Recovery_Cause{.Failed, .Cancelled, .Timed_Out, .Out_Of_Memory, .Internal}
	for cause in causes {
		value, problem := recover(&p, 1, cause)
		testing.expect(t, problem.code == .None && !value.recovered && value.text == "")
	}
	_, problem := recover(&p, 0, .Recoverable)
	testing.expect_value(t, problem.code, .Usage)
	release(&p)
	_, problem = literal(&p, 0)
	testing.expect_value(t, problem.code, .Internal)
	_, problem = operand(&p, 0)
	testing.expect_value(t, problem.code, .Internal)
	_, problem = item_text(&p, 0, 0)
	testing.expect_value(t, problem.code, .Internal)
	_, problem = project(&p, 0, "")
	testing.expect_value(t, problem.code, .Internal)
	_, problem = recover(&p, 0, .Recoverable)
	testing.expect_value(t, problem.code, .Internal)
}
