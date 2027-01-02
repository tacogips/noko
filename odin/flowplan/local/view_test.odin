#+test
package local

import "core:testing"
import "core:mem"
import "base:runtime"
import fp ".."
import fr "../../flowrun"

@(test)
view_copies_wave_and_roles :: proc(t: ^testing.T) {
	source :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer fp.release(&p)
	v, code := make_view(&p, context.allocator)
	if !testing.expect(t, code == .None) {return}
	defer release_view(&v)
	testing.expect(t, !v.plan.admitted)
	testing.expect_value(t, v.plan.n_nodes, 2)
	testing.expect_value(t, v.plan.n_steps, 3)
	testing.expect_value(t, v.plan.entry, 0)
	for expected, i in ([3]struct{id, node: string, kind: fr.Node_Kind}{
		{"start", "seed", .Literal}, {"each", "copy", .Pass}, {"end", "copy", .Pass},
	}) {
		testing.expect_value(t, fr.plan_step_id(v.plan, u32(i)), expected.id)
		testing.expect_value(t, fr.plan_node_id(v.plan, u32(i)), expected.node)
		testing.expect_value(t, fr.plan_node_kind(v.plan, u32(i)), expected.kind)
	}
	testing.expect_value(t, fr.plan_literal(v.plan, 0), "go")
	testing.expect_value(t, fr.plan_item(v.plan, 0, 0), "left")
	testing.expect_value(t, fr.plan_item(v.plan, 0, 1), "right")
	testing.expect_value(t, v.plan.steps[1].role, .Worker)
	testing.expect_value(t, v.plan.steps[1].follow, 2)
	r := fr.plan_route(v.plan, 0, nil)
	testing.expect_value(t, r.kind, .Fanout)
	testing.expect_value(t, r.worker, 1)
	testing.expect_value(t, r.join, 2)
	testing.expect_value(t, r.n, 2)
	testing.expect_value(t, r.c, 2)
	testing.expect_value(t, fr.plan_route(v.plan, 2, nil).kind, .Sink)
}

@(test)
view_branch_owns_operands :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"n"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	v, code := make_view(&p, context.allocator)
	fp.release(&p)
	if !testing.expect(t, code == .None) {return}
	defer release_view(&v)
	testing.expect(t, !v.plan.admitted)
	testing.expect_value(t, fr.plan_literal(v.plan, 0), "go")
	testing.expect_value(t, fr.plan_route(v.plan, 0, transmute([]u8)string("go")).next, 1)
	testing.expect_value(t, fr.plan_route(v.plan, 0, transmute([]u8)string("GO")).next, 2)
}

View_Audit :: struct { attempts, fail_at, live: int }
view_audit_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^View_Audit)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		a.attempts += 1
		if a.attempts == a.fail_at {return nil, .Out_Of_Memory}
	}
	result, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {a.live += 1}
		if mode == .Free && old_memory != nil {a.live -= 1}
	}
	return result, err
}

@(test)
view_allocation_failures_release_owners :: proc(t: ^testing.T) {
	p, d := fp.compile(transmute([]u8)string(#load("../../../examples/workflows/fanout.json", string)), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer fp.release(&p)
	baseline := View_Audit{}
	v, code := make_view(&p, mem.Allocator{procedure=view_audit_allocator, data=&baseline})
	if !testing.expect(t, code == .None) {return}
	release_view(&v)
	testing.expect_value(t, baseline.live, 0)
	testing.expect(t, baseline.attempts > 0)
	for n in 1..=baseline.attempts {
		audit := View_Audit{fail_at=n}
		failed, err := make_view(&p, mem.Allocator{procedure=view_audit_allocator, data=&audit})
		testing.expect_value(t, err, .Out_Of_Memory)
		testing.expect(t, failed.plan == nil && failed.pool == nil)
		release_view(&failed)
		testing.expect_value(t, audit.live, 0)
	}
}

// The adapter preserves unconditional routes and all remaining node kinds.
@(test)
view_local_fail_agent_accessors :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"l","kind":"literal","text":"go"},{"id":"agent","kind":"agent"},{"id":"f","kind":"fail"}],"steps":[{"id":"a","nodeId":"l"},{"id":"b","nodeId":"agent"},{"id":"c","nodeId":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
 p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
 if !testing.expect(t, d.code == .None) {return}
 defer fp.release(&p)
 v, code := make_view(&p, context.allocator)
 if !testing.expect(t, code == .None) {return}
 defer release_view(&v)
 testing.expect_value(t, fr.plan_node_kind(v.plan, 1), .Agent)
 testing.expect_value(t, fr.plan_node_kind(v.plan, 2), .Fail)
 testing.expect_value(t, fr.plan_step_id(v.plan, 1), "b")
 testing.expect_value(t, fr.plan_node_id(v.plan, 1), "agent")
 testing.expect_value(t, fr.plan_route(v.plan, 0, nil).kind, .Local)
 testing.expect_value(t, fr.plan_route(v.plan, 0, nil).next, 1)
 testing.expect_value(t, fr.plan_route(v.plan, 1, nil).next, 2)
 testing.expect_value(t, fr.plan_route(v.plan, 2, nil).kind, .Sink)
}
