#+test
package flowplan

import "core:testing"
import "core:strings"

MIXED_SOURCE :: `{"format":"noko-plan-2","id":"t","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"s","kind":"data","data":{"op":"noko/array-batch","config":{"items":[{"id":"z","deps":[]},{"id":"a","deps":[]}],"size":1,"bindItems":true,"uniqueBy":"id"}}},{"id":"w","kind":"command","command":{"argv":["/usr/bin/true"],"output":"stdout","repeatable":true}},{"id":"e","kind":"workflow","workflow":{"id":"offline","inputAs":"text","parameter":"batch"}},{"id":"j","kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"s","selectedIdsFrom":"/ids"}}}],"steps":[{"id":"e","nodeId":"e"},{"id":"seed","nodeId":"seed"},{"id":"j","nodeId":"j"},{"id":"w","nodeId":"w"},{"id":"s","nodeId":"s"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","joinStepId":"j","fanoutDecl":{"itemsFrom":"/items","dependencies":{"branchIdFrom":"/0/id","dependsOnFrom":"/0/deps"},"failurePolicy":"collect-all","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}},"indexTargets":[{"targetStepId":"w","retryFailed":true},{"targetStepId":"e","calleeDigest":"1111111111111111111111111111111111111111111111111111111111111111"}]}},{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}}]}`

@(test)
mixed_mapping :: proc(t: ^testing.T) {
	plan, diagnostic := compile(transmute([]u8)string(MIXED_SOURCE),nil,context.allocator)
	defer release(&plan)
	testing.expect_value(t,diagnostic.code,Code.None)
}


@(test)
mixed_mapping_is_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for row in ([?][2]string{
		{"noko-plan-2", "noko-plan-1"},
		{`"retryFailed":true`, `"retryFailed":false`},
		{`"concurrency":2`, `"concurrency":1`},
		{"shared-workspace","read-only"},
		{"collect-all","collect-partial"},
		{`"failurePolicy":"collect-all"`, `"failurePolicy":"collect-all","retryFailed":false`},
		{`"id":"a","deps":[]`, `"id":"a","deps":["a"]`},
		{`"id":"z","deps":[]`, `"id":"z","deps":["a","a"]`},
		{`"targetStepId":"e"`, `"targetStepId":"w"`},
		{`"inputAs":"text","parameter":"batch"`, `"inputAs":"object"`},
		{`"itemsFrom":"/items"`, `"items":[]`},
		{`"indexTargets":`, `"targetStepId":"w","indexTargets":`},
		{`"selectedIdsFrom":"/ids"`, `"selectedIdsFrom":"/id"`},
	}) {
		altered, replaced := strings.replace_all(MIXED_SOURCE,row[0],row[1],context.temp_allocator)
		if !testing.expect(t,replaced) {return}
		plan, diagnostic := compile(transmute([]u8)altered,nil,context.allocator)
		release(&plan)
		testing.expect(t,diagnostic.code != .None,row[0])
	}
}
