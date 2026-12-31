package runhost

import "core:testing"
import fp "../flowplan"
import spec "../connectors/x/spec"

@(test)
x_saved_contract_rejects_extended_authority_before_dispatch :: proc(t: ^testing.T) {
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
	_, extended := x_workflow_command(view, &grant, true)
	view.choices, grant.choices = {}, {}
	args[spec.parameter_index(view.operation, "dryRun")] = true
	view.operands.args = spec.arguments(view.operation, args)
	_, dry := x_workflow_command(view, &grant, true)
	testing.expect(t, !swapped && !extended && !dry)
	testing.expect_value(t, fp.x_workflow_lookup("digest"), fp.Social_Row{})
	testing.expect_value(t, fp.x_workflow_lookup("rules.validate"), fp.Social_Row{})
}
