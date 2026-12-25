#+test
package runhost

import "core:testing"

@(private)
INHERITED :: `{"format":"noko-plan-1","id":"root","extends":"base","steps":[{"id":"work","nodeId":"a","input":{"kind":"prefix","value":"ask-"}}],"bases":[{"id":"base","entryStepId":"seed","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"seed","nodeId":"n"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}]}`

@(test)
admit_accepts_inherited_plan_with_agent_consent :: proc(t: ^testing.T) {
	ad, code := admit_source(transmute([]u8)string(INHERITED), true, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	testing.expect(t, plan != nil)
	testing.expect_value(t, plan.agents, 1)
	testing.expect(t, ad.revision != [32]u8{} && ad.instance != [32]u8{})
	// Identical bytes give identical digests.
	ad2, code2 := admit_source(transmute([]u8)string(INHERITED), true, context.allocator)
	if !testing.expect_value(t, code2, "") {return}
	defer admitted_release(&ad2)
	testing.expect(t, ad.revision == ad2.revision && ad.instance == ad2.instance)
}

@(test)
admit_refuses_without_consent_and_malformed :: proc(t: ^testing.T) {
	ad, code := admit_source(transmute([]u8)string(INHERITED), false, context.allocator)
	testing.expect_value(t, code, "denied")
	testing.expect(t, !ad.has)
	_, bad := admit_source(transmute([]u8)string(`{"format":"noko-plan-1"`), true, context.allocator)
	testing.expect_value(t, bad, "invalid_json")
	lad, legacy := admit_source(transmute([]u8)string(`{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`), false, context.allocator)
	testing.expect_value(t, legacy, "")
	admitted_release(&lad)
}
