#+test
package tiktokbusiness_saved_test

import "core:strings"
import "core:testing"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"
import spec "../../../../odin/connectors/tiktokbusiness/spec"

BEGIN :: `{"format":"noko-plan-2","id":"tiktok_status_only","entryStepId":"start","nodes":[
{"id":"begin","kind":"literal","text":"starting"},
{"id":"pause","kind":"native","native":{"op":"tiktok-business.campaigns.status.update",
"version":1,"account":"bw","operands":`
END :: `}}],"steps":[{"id":"start","nodeId":"begin"},{"id":"change","nodeId":"pause"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"change"}}]}`
OPERANDS :: `{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}`

@(test)
tiktokbusiness_saved_compiler_lowers_and_checks_assertions :: proc(t: ^testing.T) {
	plan, diagnostic := fp.compile(transmute([]u8)string(BEGIN + OPERANDS + END), nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
	step, has_step := fp.step(&plan, 1)
	if !testing.expect(t, has_step) {return}
	op, value, decoded := fp.native(&plan, step.node)
	view, typed := value.(fp.TikTok_Business_View)
	if !testing.expect(t, decoded && typed && op == .TikTok_Business &&
		view.operation == .Campaigns_Status_Update && view.account == "bw") {return}
	input, update := view.operands.(spec.Campaign_Update)
	testing.expect(t, update && input.advertiser == "123" && input.resource == "456" &&
		input.family == "MANUAL" && input.status == "DISABLE")
	right := rh.TikTok_Business_Grant{operation = view.operation, account = "bw"}
	testing.expect(t, rh.tiktokbusiness_workflow_rights(view, &right, true))
	testing.expect(t, !rh.tiktokbusiness_workflow_rights(view, &right, false))
	right.approval = {apply = "01000000000000000000000000000000",
		confirm = "0100000000000000000000000000000000000000000000000000000000000000",
		assertions = {status = "DISABLE"}}
	testing.expect(t, rh.tiktokbusiness_workflow_rights(view, &right, false))
	right.approval.assertions.status = "ENABLE"
	testing.expect(t, !rh.tiktokbusiness_workflow_rights(view, &right, false))
	right.approval.assertions.status = "DISABLE"
	right.rights.related[15] = {"ads.list", "br"}
	testing.expect(t, !rh.tiktokbusiness_workflow_rights(view, &right, false))
}

@(test)
tiktokbusiness_saved_compiler_refuses_duplicate_and_surplus_operands :: proc(t: ^testing.T) {
	for operands in ([]string{
		`{"advertiserId":"123","resourceId":"456","resourceId":"789","resourceFamily":"MANUAL","status":"DISABLE"}`,
		`{"advertiserId":"123","resourceId":"456","resourceFamily":"AUTOMATIC","status":"DISABLE"}`,
		`{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE","extra":"x"}`,
		`{"advertiserId":123,"resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}`,
	}) {
		source, err := strings.concatenate({BEGIN, operands, END})
		if !testing.expect(t, err == nil) {return}
		plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		testing.expect(t, plan == nil && diagnostic.code != .None)
		fp.release(&plan)
		delete(source)
	}
}
