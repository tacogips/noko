package runhost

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
