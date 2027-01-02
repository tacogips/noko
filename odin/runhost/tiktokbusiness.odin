package runhost

import fp "../flowplan"
import spec "../connectors/tiktokbusiness/spec"

// Check the entire comparable grant, including unused array tails.
tiktokbusiness_workflow_rights :: proc(view: fp.TikTok_Business_View, grant: ^TikTok_Business_Grant, preview: bool) -> bool {
	if grant == nil || view.version != spec.VERSION || view.operation != grant.operation ||
	   view.account != grant.account || !spec.alias_valid(view.account) ||
	   spec.validate(view.operation, view.operands) != .Ok {return false}
	rights: Social_Rights
	if view.operation == .Advertisers_List {
		aux := grant.rights.related[0]
		if aux.operation != spec.get(view.operation).name || !spec.alias_valid(aux.account) ||
		   aux.account == view.account {return false}
		rights.related[0], rights.related_count = aux, 1
	}
	if file, present := view.operands.(spec.Report_File); present {
		rights.read.paths[0], rights.read.count = file.file.path, 1
	}
	if grant.rights != rights {return false}
	if preview || spec.get(view.operation).role == .Reader {return grant.approval == {}}
	status: string
	#partial switch value in view.operands {
	case spec.Campaign_Update: status = value.status
	case spec.Adgroup_Update: status = value.status
	case spec.Ad_Update: status = value.status
	}
	return status != "" && grant.approval.assertions == (Social_Assertions{status = status}) &&
		tiktokbusiness_hex(grant.approval.apply, 32) && tiktokbusiness_hex(grant.approval.confirm, 64)
}

@(private = "file")
tiktokbusiness_hex :: proc(value: string, length: int) -> bool {
	if len(value) != length {return false}
	nonzero := false
	for c in value {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
		if c != '0' {nonzero = true}
	}
	return nonzero
}
