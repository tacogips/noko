#+test
package runhost

import "core:mem"
import "core:strings"
import "core:testing"
import fp "../flowplan"
import spec "../connectors/x/spec"

@(test)
x_saved_contract_pins_mode_and_selector_authority :: proc(t: ^testing.T) {
	selected := spec.Selection{fields = {0 = "summary"}, count = 1}
	args: [spec.MAX_ARGS]spec.Value
	args[0] = spec.Raw_JSON(`[{"value":"fixture"}]`)
	operands, decoded := fp.x_workflow_operands(.update_stream_rules, args, selected, 30_000, "")
	if !testing.expect(t, decoded) {return}
	view := fp.X_View{version = spec.VERSION, operation = .update_stream_rules, account = "writer", operands = operands}
	grant := X_Grant{operation = view.operation, account = view.account, primary = {41, "update_stream_rules"}}
	command, permitted := x_workflow_command(view, &grant, true)
	testing.expect(t, permitted)
	testing.expect_value(t, command.primary, grant.primary)

	grant.primary = {76, "rules.validate"}
	_, swapped := x_workflow_command(view, &grant, true)
	grant.primary = {41, "update_stream_rules"}
	choices, ok := spec.decode_choices(view.operation, spec.LEGACY_ORIGIN, "oauth1")
	testing.expect(t, ok)
	view.choices, grant.choices = choices, choices
	extended, explicit := x_workflow_command(view, &grant, true)
	grant.choices = {}
	_, omitted := x_workflow_command(view, &grant, true)
	view.choices, grant.choices = {}, {}
	args[spec.parameter_index(view.operation, "dryRun")] = true
	view.operands.args = spec.arguments(view.operation, args)
	_, dry := x_workflow_command(view, &grant, true)
	grant.primary = spec.secondary_right(.Rules_Validate)
	validation, read := x_workflow_command(view, &grant, false)
	_, preview_dry := x_workflow_command(view, &grant, true)
	testing.expect(t, !swapped && explicit && !omitted && !dry && read && !preview_dry)
	testing.expect(t, extended.origin == .Twitter && extended.credential == .OAuth1 && validation.verb == .Read)
	testing.expect_value(t, fp.x_workflow_lookup("digest").approval, fp.Approval_Mode.By_Operands)
	testing.expect_value(t, fp.x_workflow_lookup("rules.validate"), fp.Social_Row{})
}

@(test)
x_saved_syntax_admits_modes_before_snapshot_and_matches_exact_rights :: proc(t: ^testing.T) {
	validation, admitted := social_select_grant("x.rules.validate", "writer", {}, {}, false)
	v, typed := validation.(X_Grant)
	if !testing.expect(t, admitted && typed) {return}
	testing.expect_value(t, v.operation, spec.ID.update_stream_rules)
	testing.expect_value(t, v.primary, spec.secondary_right(.Rules_Validate))
	_, wrong := social_select_grant("x.rules.validate", "writer", {}, {}, true)
	_, wrong_family := social_select_grant("youtube.videos", "writer", {x_credential = "oauth1"}, {}, false)
	_, zero := social_select_grant("x.update_stream_rules", "writer", {},
		{apply = "00000000000000000000000000000000", confirm = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
		false)
	_, half := social_select_grant("x.digest", "offline", {}, {apply = "11111111111111111111111111111111"}, false)
	testing.expect(t, !wrong && !wrong_family && !zero && !half)
}

@(test)
x_saved_commitments_preserve_legacy_and_bind_extended_launches :: proc(t: ^testing.T) {
	begin :: `{"format":"noko-plan-2","id":"x-saved","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"native","kind":"native","native":`
	end :: `}],"steps":[{"id":"start","nodeId":"seed"},{"id":"effect","nodeId":"native"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"effect"}}]}`
	coord := Catalog_Coord{authority = {0 = 1}, id = "x-saved", sequence = 1}
	prior_preview, prior_launch: [32]u8
	for literal, i in ([?]string{
		`{"op":"x.account_me","version":1,"account":"xr","operands":{"select":"id"}}`,
		`{"op":"x.hide_reply","version":1,"account":"xw","operands":{"postId":"42","hidden":false,"select":"ok"}}`,
		`{"op":"x.hide_reply","version":1,"account":"xw","operands":{"postId":"42","hidden":false,"select":"ok","origin":"api.twitter.com","credential":"oauth1"}}`,
		`{"op":"x.account_me","version":1,"account":"xr","operands":{"select":"id","origin":"api.x.com","credential":"bearer"}}`,
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		source, err := strings.concatenate({begin, literal, end}, a)
		if !testing.expect(t, err == nil) {return}
		plan, diagnostic := fp.compile(transmute([]u8)source, nil, a)
		defer fp.release(&plan)
		if !testing.expect_value(t, diagnostic.code, fp.Code.None) {return}
		pinned, op, native, loaded := native_service_preview(&plan, coord, 1)
		view, typed := native.(fp.X_View)
		if !testing.expect(t, loaded && op == .X && typed) {return}
		grant := X_Grant{operation = view.operation, account = view.account, primary = spec.operation_right(view.operation)}
		if i == 2 {
			choices, decoded := spec.decode_choices(view.operation, "api.twitter.com", "oauth1")
			if !testing.expect(t, decoded) {return}
			grant.choices = choices
		} else if i == 3 {
			choices, decoded := spec.decode_choices(view.operation, "api.x.com", "bearer")
			if !testing.expect(t, decoded) {return}
			grant.choices = choices
		}
		preview, selected := x_saved_preview_commitment(pinned, view, &grant)
		if !testing.expect(t, selected) {return}
		if view.operation == .hide_reply {
			command, allowed := x_workflow_command(view, &grant, true, a)
			if !testing.expect(t, allowed && command.verb == .Plan) {return}
			grant.approval = {apply = "11111111111111111111111111111111",
				confirm = "2222222222222222222222222222222222222222222222222222222222222222"}
		}
		dispatch := Native_Connector_Dispatch{preview = pinned, policy = {0 = 1}, device = 2, inode = 3,
			ticket = {run_id = 12, step = pinned.step_index, serial = 1}}
		sealed_preview, launch, sealed := x_saved_commitments(dispatch, view, &grant)
		if !testing.expect(t, sealed && launch != {} && sealed_preview == preview) {return}
		base_preview, base_selected := x_preview_commitment(pinned)
		base_launch, base_sealed := x_launch_commitment(dispatch)
		if !testing.expect(t, base_selected && base_sealed) {return}
		testing.expect_value(t, sealed_preview == base_preview, i == 0)
		testing.expect_value(t, launch == base_launch, i == 0)
		testing.expect(t, preview != prior_preview && launch != prior_launch)
		prior_preview, prior_launch = preview, launch

		other_run := dispatch
		other_run.ticket.run_id += 1
		other_preview, other_launch, other_sealed := x_saved_commitments(other_run, view, &grant)
		testing.expect(t, other_sealed && other_preview == preview && other_launch != launch)
		other_snapshot := dispatch
		other_snapshot.preview.snapshot.sequence += 1
		other_preview, other_launch, other_sealed = x_saved_commitments(other_snapshot, view, &grant)
		testing.expect(t, other_sealed && other_preview != preview && other_launch != launch)
		other_run.ticket.step = 0
		bad_preview, bad_launch, accepted := x_saved_commitments(other_run, view, &grant)
		testing.expect(t, !accepted && bad_preview == {} && bad_launch == {})

		wrong := grant
		wrong.account = "other"
		bad_preview, bad_launch, accepted = x_saved_commitments(dispatch, view, &wrong)
		testing.expect(t, !accepted && bad_preview == {} && bad_launch == {})
		if grant.choices != {} {
			wrong = grant
			wrong.choices = {}
			bad_preview, bad_launch, accepted = x_saved_commitments(dispatch, view, &wrong)
			testing.expect(t, !accepted && bad_preview == {} && bad_launch == {})
		}
	}
}

@(test)
x_saved_stream_requires_literal_output_and_exact_create_grant :: proc(t: ^testing.T) {
	selection := spec.Selection{fields = {0 = "id"}, count = 1}
	operands, decoded := fp.x_workflow_operands(.stream_sample, {}, selection, 30_000, "")
	if !testing.expect(t, decoded) {return}
	view := fp.X_View{version = spec.VERSION, operation = operands.id, account = "xr", operands = operands}
	grant := X_Grant{operation = view.operation, account = view.account, primary = spec.operation_right(view.operation)}
	_, sink_missing := x_workflow_command(view, &grant, false)
	view.output = "/private/fixture/events.jsonl"
	_, grant_missing := x_workflow_command(view, &grant, false)
	grant.rights.create = {paths = {0 = "/private/fixture/other.jsonl"}, count = 1}
	_, grant_wrong := x_workflow_command(view, &grant, false)
	grant.rights.create.paths[0] = view.output
	command, admitted := x_workflow_command(view, &grant, false)
	testing.expect(t, !sink_missing && !grant_missing && !grant_wrong && admitted)
	testing.expect_value(t, command.output_path, view.output)
}
