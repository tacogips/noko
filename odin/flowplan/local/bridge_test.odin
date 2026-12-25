#+test
package local

import "core:testing"
import fp ".."

@(test)
bridge_owner_is_admitted_and_released :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"a","nodeId":"n"}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer fp.release(&p)
	o, code := open_owner(&p, {roles = {.Compute, .Assistant}}, context.allocator)
	if !testing.expect_value(t, code, fp.Code.None) {return}
	plan := owner_plan(&o)
	testing.expect(t, plan != nil && plan.admitted)
	release_owner(&o)
	testing.expect(t, owner_plan(&o) == nil)
	release_owner(&o)
}

@(test)
bridge_refuses_denied_caps_and_nil :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer fp.release(&p)
	o, code := open_owner(&p, {roles = {.Compute, .Assistant}, agent = false}, context.allocator)
	testing.expect_value(t, code, fp.Code.Denied)
	testing.expect(t, owner_plan(&o) == nil)
	_, nil_code := open_owner(nil, {}, context.allocator)
	testing.expect_value(t, nil_code, fp.Code.Internal)
}
