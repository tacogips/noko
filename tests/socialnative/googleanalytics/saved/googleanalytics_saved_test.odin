package googleanalytics_saved_consumer

import "core:mem"
import "core:strings"
import "core:testing"
import ga "../../../../odin/connectors/googleanalytics"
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
	googleanalytics_saved_wire_parity(t)
}

googleanalytics_saved_wire_parity :: proc(t: ^testing.T) {
	cases := []struct{step: string, cli: []string}{
		{`{"op":"google-analytics.ga_accounts","version":1,"account":"ar","operands":{"showDeleted":false,"page":{"pageSize":200,"nextPageToken":"a\u002b/="}}}`,
		 {"ga_accounts", "--account", "ar", "--grant", "ga_accounts", "--show-deleted", "false",
		  "--page", `{"pageSize":200,"nextPageToken":"a+/="}`}},
		{`{"op":"google-analytics.ga_run_report","version":1,"account":"ar","operands":{"property":"properties\/123","request":{"metrics":[{"name":"sessions"}],"limit":1},"select":"row\u0043ount"}}`,
		 {"ga_run_report", "--account", "ar", "--grant", "ga_run_report", "--property", "properties/123",
		  "--request", `{"limit":1,"metrics":[{"name":"sessions"}]}`, "--select", "rowCount"}},
	}
	for item in cases {
		source, alloc := strings.concatenate({BEGIN, item.step, END})
		if !testing.expect(t, alloc == nil) do return
		plan, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		mem.zero_slice(transmute([]u8)source)
		delete(source)
		defer fp.release(&plan)
		if !testing.expect_value(t, diagnostic.code, fp.Code.None) do continue
		step, loaded := fp.step(&plan, fp.Step_Index(1))
		if !testing.expect(t, loaded) do continue
		op, native, ok := fp.native(&plan, step.node)
		view, typed := native.(fp.Google_Analytics_View)
		if !testing.expect(t, ok && typed && op == .Google_Analytics) do continue
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		cli, parsed := ga.parse(item.cli, a)
		if !testing.expect(t, parsed) do continue
		testing.expect_value(t, view.operation, cli.id)
		testing.expect_value(t, view.account, cli.account)
		args, _ := spec.unpack(view.operands)
		cli_args, _ := spec.unpack(cli.operands)
		testing.expect_value(t, string(args.select), string(cli_args.select))
		saved_target, cli_target: [16384]u8
		saved_body, cli_body: [spec.MAX_DOCUMENT]u8
		saved_wire, saved_ok := ga.build_wire(view.operation, view.operands, saved_target[:], saved_body[:], a)
		cli_wire, cli_ok := ga.build_wire(cli.id, cli.operands, cli_target[:], cli_body[:], a)
		if !testing.expect(t, saved_ok && cli_ok) do continue
		testing.expect_value(t, saved_wire.method, cli_wire.method)
		testing.expect_value(t, saved_wire.authority, cli_wire.authority)
		testing.expect_value(t, saved_wire.target, cli_wire.target)
		testing.expect_value(t, string(saved_wire.body), string(cli_wire.body))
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
		`{"op":"google-analytics.ga_accounts","version":1,"account":"ar","operands":{"page":{"pageSize":201}}}`,
		`{"op":"google-analytics.ga_accounts","version":1,"account":"ar","operands":{"page":{"pageSize":1.0}}}`,
		`{"op":"google-analytics.ga_accounts","version":1,"account":"ar","operands":{"showDeleted":"false"}}`,
		`{"op":"google-analytics.ga_account","version":1,"account":"ar","operands":{"name":"accounts/1","n\u0061me":"accounts/2"}}`,
		`{"op":"google-analytics.ga_delete_property","version":1,"account":"aa","operands":{"name":"properties/123","confirm":"properties/123"}}`,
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
