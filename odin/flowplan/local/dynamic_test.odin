#+test
package local

import "core:testing"
import "core:mem"
import fp ".."
import fr "../../flowrun"

@(test)
a_dynamic_edge_lowers_without_items :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"{}"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"/a~1b","concurrency":2}}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect(t, d.code == .None) {return}
	defer fp.release(&p)
	v, code := make_view(&p, context.allocator)
	if !testing.expect(t, code == .None) {return}
	defer release_view(&v)
	testing.expect_value(t, v.plan.steps[0].succ, fr.Succ_Kind.Fanout)
	testing.expect_value(t, v.plan.steps[0].n_items, u32(0))
	testing.expect_value(t, v.plan.steps[0].conc, u32(2))
	testing.expect_value(t, v.plan.dynamics, 1)
	// Literal and pass only, yet the run needs versioned records.
	testing.expect_value(t, v.plan.versioned, 1)
	testing.expect(t, fr.plan_dynamic(v.plan))
	testing.expect(t, fr.plan_dynamic_source(v.plan, 0))
	testing.expect(t, fr.plan_dynamic_worker(v.plan, 1) && !fr.plan_dynamic_worker(v.plan, 2))
	testing.expect_value(t, fr.plan_items_from(v.plan, 0), "/a~1b")
	// The route alone carries no item count, so a runner without the feature
	// fails closed.
	r := fr.plan_route(v.plan, 0, nil)
	testing.expect(t, r.kind == .Fanout && r.n == 0 && r.worker == 1 && r.join == 2)
}

@(test)
dependency_selectors_are_lowered_into_the_owned_view :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"{}"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"p"},{"id":"j","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"itemsFrom":"","dependencies":{"branchIdFrom":"/a~1b","dependsOnFrom":""},"failurePolicy":"collect-partial"}}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	baseline: View_Audit
	v, code := make_view(&p, mem.Allocator{procedure = view_audit_allocator, data = &baseline})
	if !testing.expect_value(t, code, fp.Code.None) {return}
	defer release_view(&v)
	for n in 1 ..= baseline.attempts {
		audit := View_Audit{fail_at = n}
		failed, err := make_view(&p, mem.Allocator{procedure = view_audit_allocator, data = &audit})
		testing.expect_value(t, err, fp.Code.Out_Of_Memory)
		testing.expect(t, failed.plan == nil && failed.pool == nil && audit.live == 0)
		release_view(&failed)
	}
	fp.release(&p)
	row := &v.plan.steps[0]
	testing.expect(t, row.dependencies && !row.retry_failed && row.failure_policy == .Collect_Partial)
	testing.expect_value(t, fr.plan_text(v.plan, row.branch_id_from), "/a~1b")
	testing.expect_value(t, fr.plan_text(v.plan, row.depends_on_from), "")
}
