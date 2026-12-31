package runhost

import fp "../flowplan"
import spec "../connectors/googleanalytics/spec"
import auth "../connectors/auth"

googleanalytics_workflow_rights :: proc(view: fp.Google_Analytics_View, grant: ^Google_Analytics_Grant, preview: bool) -> bool {
	if grant == nil || view.version != spec.VERSION || !auth.valid_name(view.account) ||
	   grant.account != view.account || grant.operation != view.operation || grant.rights != {} ||
	   spec.validate(view.operation, view.operands) != .Ok {
		return false
	}
	row := spec.get(view.operation)
	if preview || row.effect == .Read do return grant.approval == {}
	if !native_approval_fields(true, grant.approval.apply, grant.approval.confirm) do return false
	if row.effect == .Delete {
		args, _ := spec.unpack(view.operands)
		target := spec.resource(args, row)
		return target != "" && grant.approval.assertions == (Social_Assertions{name = target, yes = true})
	}
	return grant.approval.assertions == {}
}
