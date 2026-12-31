package runhost

import "core:strings"
import auth "../connectors/auth"
import spec "../connectors/metamarketing/spec"
import fp "../flowplan"

metamarketing_workflow_rights :: proc(view: fp.Meta_Marketing_View, grant: ^Meta_Marketing_Grant, preview: bool) -> bool {
    if grant == nil || view.version != spec.VERSION || view.operation != grant.operation ||
       view.account != grant.account || !auth.valid_name(view.account) ||
       spec.validate(view.operation, view.operands) != .Valid {return false}
    row := spec.get(view.operation)
    if row.id == .Invalid || row.effect == .Local_Write {return false}
    expected_rights: Social_Rights
    if view.operation == .Plan_Apply {
        input, typed := view.operands.(spec.Write)
        if !typed || input.input.length == 0 || input.input.sha256 == {} {return false}
        expected_rights.read.count = 1
        expected_rights.read.paths[0] = input.input.path
    }
    if grant.rights != expected_rights {return false}
    if preview || row.effect == .Read {return grant.approval == {}}
    if !native_approval_fields(true, grant.approval.apply, grant.approval.confirm) {return false}
    assertions: Social_Assertions
    switch value in view.operands {
    case spec.Write:
        assertions.account, assertions.status = value.target_account, "PAUSED"
        if row.shape == .Create {
            account, _, edge := strings.partition(grant.approval.assertions.path, "/")
            if account != value.target_account || edge != row.edge {return false}
            assertions.path = grant.approval.assertions.path
        } else if row.shape == .Plan_File {
            if !spec.write_path(grant.approval.assertions.path, value.target_account) {return false}
            assertions.path = grant.approval.assertions.path
        } else {
            assertions.path = value.path
        }
    case spec.Delete:
        assertions.id, assertions.path = value.id, value.path
    case spec.Read, spec.Offline: return false
    }
    return grant.approval.assertions == assertions
}
