package googleanalytics_saved_consumer

import "core:strings"
import "core:testing"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"
import spec "../../../../odin/connectors/googleanalytics/spec"

BEGIN :: `{"format":"noko-plan-2","id":"analytics","entryStepId":"start","nodes":[{"id":"literal","kind":"literal","text":"go"},{"id":"native","kind":"native","native":`
END :: `}],"steps":[{"id":"start","nodeId":"literal"},{"id":"effect","nodeId":"native"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"effect"}}]}`

@(test)
googleanalytics_saved_native_and_grant :: proc(t: ^testing.T) {
	for item in ([]struct{step, resource: string, deletion: bool}{
		{`{"op":"google-analytics.ga_account","version":1,"account":"ar","operands":{"name":"accounts/1","select":"displayName"}}`,
		 "accounts/1", false},
		{`{"op":"google-analytics.ga_delete_property","version":1,"account":"aa","operands":{"name":"properties/123"}}`,
		 "properties/123", true},
	}) {
		source, allocated := strings.concatenate({BEGIN, item.step, END})
		if !testing.expect(t, allocated == nil) do return
		defer delete(source)
		plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		defer fp.release(&plan)
		if !testing.expect_value(t, diagnostic.code, fp.Code.None) do continue
		step, loaded := fp.step(&plan, fp.Step_Index(1))
		if !testing.expect(t, loaded) do continue
		op, native, ok := fp.native(&plan, step.node)
		view, typed := native.(fp.Google_Analytics_View)
		if !testing.expect(t, ok && typed && op == .Google_Analytics) do continue
		row := spec.get(view.operation)
		args, _ := spec.unpack(view.operands)
		testing.expect_value(t, spec.resource(args, row), item.resource)
		grant := rh.Google_Analytics_Grant{operation = view.operation, account = view.account}
		testing.expect(t, rh.googleanalytics_workflow_rights(view, &grant, true))
		if item.deletion {
			testing.expect(t, !rh.googleanalytics_workflow_rights(view, &grant, false))
			grant.approval = {
				apply = "12345678901234567890123456789012",
				confirm = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
				assertions = {yes = true, name = item.resource},
			}
			testing.expect(t, rh.googleanalytics_workflow_rights(view, &grant, false))
			grant.approval.assertions.name = "properties/456"
			testing.expect(t, !rh.googleanalytics_workflow_rights(view, &grant, false))
			grant.approval.assertions.name = item.resource
		}
		grant.rights.paid = true
		testing.expect(t, !rh.googleanalytics_workflow_rights(view, &grant, false))
		grant.rights.paid = false
		grant.account = "other"
		testing.expect(t, !rh.googleanalytics_workflow_rights(view, &grant, false))
	}
}

@(test)
googleanalytics_saved_literal_refusals :: proc(t: ^testing.T) {
	cases := []string{
		`{"op":"google-analytics.ga_create_property","version":1,"account":"aw","operands":{}}`,
		`{"op":"google-analytics.ga_account","version":2,"account":"ar","operands":{"name":"accounts/1"}}`,
		`{"op":"google-analytics.ga_account","version":1,"account":"ar","operands":{"name":"accounts/1","endpoint":"https://localhost"}}`,
		`{"op":"google-analytics.ga_delete_property","version":1,"account":"aa","operands":{"name":"accounts/1"}}`,
		`{"op":"google-analytics.gtm_tags","version":1,"account":"ar","operands":{"parent":"accounts/1/containers/2/workspaces/3","page":{"pageSize":1}}}`,
	}
	for native in cases {
		source, allocated := strings.concatenate({BEGIN, native, END})
		if !testing.expect(t, allocated == nil) do return
		defer delete(source)
		plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		defer fp.release(&plan)
		testing.expect(t, diagnostic.code != .None)
	}
}
