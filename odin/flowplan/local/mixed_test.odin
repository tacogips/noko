#+test
package local

import "core:mem"
import "core:testing"
import fp ".."
import fc "../../flowcore"

@(test)
mixed_view_owns_both_routes :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"t","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"s","kind":"data","data":{"op":"noko/array-batch","config":{"items":[{"id":"z","deps":[]},{"id":"a","deps":[]}],"size":1,"bindItems":true,"uniqueBy":"id"}}},{"id":"w","kind":"command","command":{"argv":["/usr/bin/true"],"output":"stdout","repeatable":true}},{"id":"e","kind":"workflow","workflow":{"id":"offline","inputAs":"text","parameter":"batch"}},{"id":"j","kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"s","selectedIdsFrom":"/ids"}}}],"steps":[{"id":"e","nodeId":"e"},{"id":"seed","nodeId":"seed"},{"id":"j","nodeId":"j"},{"id":"w","nodeId":"w"},{"id":"s","nodeId":"s"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","joinStepId":"j","fanoutDecl":{"itemsFrom":"/items","dependencies":{"branchIdFrom":"/0/id","dependsOnFrom":"/0/deps"},"failurePolicy":"collect-all","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}},"indexTargets":[{"targetStepId":"w","retryFailed":true},{"targetStepId":"e","calleeDigest":"1111111111111111111111111111111111111111111111111111111111111111"}]}},{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}}]}`
	raw := [len(source)]u8{}
	copy(raw[:],source)
	p, diagnostic := fp.compile(raw[:],nil,context.allocator)
	if !testing.expect_value(t,diagnostic.code,fp.Code.None) {return}
	defer fp.release(&p)
	baseline: View_Audit
	v, code := make_view(&p,mem.Allocator{procedure = view_audit_allocator,data = &baseline})
	if !testing.expect_value(t,code,fp.Code.None) {return}
	defer release_view(&v)
	for n in 1..=baseline.attempts {
		audit := View_Audit{fail_at = n}
		failed, reason := make_view(&p,mem.Allocator{procedure = view_audit_allocator,data = &audit})
		testing.expect_value(t,reason,fp.Code.Out_Of_Memory)
		testing.expect(t,failed.plan == nil && failed.pool == nil && audit.live == 0)
		release_view(&failed)
	}
	mem.zero_explicit(&raw,len(raw))
	fp.release(&p)
	first, local_ok := fc.mixed_target(v.plan,4,0)
	second, external_ok := fc.mixed_target(v.plan,4,1)
	testing.expect(t,local_ok && first.step == 3 && first.kind == .Command && first.retry_failed)
	testing.expect(t,external_ok && second.step == 0 && second.kind == .Workflow && !second.retry_failed)
	testing.expect_value(t,fc.plan_step_id(v.plan,second.step),"e")
	testing.expect_value(t,v.plan.steps[4].mixed.callee_digest[31],u8(0x11))
	_, unknown := fc.mixed_target(v.plan,4,2)
	testing.expect(t,!unknown)
}
