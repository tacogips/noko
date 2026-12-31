package runhost

import fp "../flowplan"
import spec "../connectors/thread/spec"

thread_workflow_rights :: proc(view: fp.Thread_View, grant: ^Thread_Grant, preview: bool) -> bool {
	entry := spec.row(view.operation)
	if grant == nil || view.version != spec.VERSION || grant.operation != view.operation ||
		grant.account != view.account || !spec.alias(view.account) ||
		!spec.saved(entry) || !spec.valid(view.operation, view.operands) {return false}
	want: Social_Rights
	reader, _ := spec.reader_need(view.operation, view.operands)
	if reader != .Invalid {
		if !spec.alias(grant.rights.reader_account) {return false}
		want.reader_account = grant.rights.reader_account
		want.reader_grant = spec.row(reader).name
	}
	if other, _ := spec.related_need(view.operation, view.operands); other != .Invalid {
		want.related[0] = {spec.row(other).name, view.account}
		want.related_count = 1
	}
	if want != grant.rights {return false}
	if preview || entry.mode != .Effect {return grant.approval == {}}
	return grant.approval.assertions == (Social_Assertions{id = spec.target(view.operation, view.operands)}) &&
		spec.hex(grant.approval.apply, 32) && spec.hex(grant.approval.confirm, 64)
}
