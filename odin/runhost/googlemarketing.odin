package runhost

import fp "../flowplan"
import spec "../connectors/googlemarketing/spec"

googlemarketing_workflow_rights :: proc(view: fp.Google_Marketing_View, grant: ^Google_Marketing_Grant, preview: bool) -> bool {
	_, valid := googlemarketing_rights(view, grant, preview)
	return valid
}

googlemarketing_rights :: proc(view: fp.Google_Marketing_View, grant: ^Google_Marketing_Grant, preview: bool) -> (spec.Rights, bool) {
	if grant == nil || view.version != spec.VERSION || grant.operation != view.operation || grant.account != view.account {
		return {}, false
	}
	row := spec.get(view.operation)
	if !spec.saved(row) || spec.validate(view.operation, view.operands) != .Valid {return {}, false}
	raw := grant.rights
	if raw.read != {} || raw.create != {} || raw.headers != {} || raw.body != {} {return {}, false}
	related := 0
	result := spec.Rights{paid = raw.paid}
	if row.shape == .Link {
		if raw.reader_grant != spec.LOOKUP_GRANT {return {}, false}
		result.reader_account = raw.reader_account
		result.client_account = raw.related[related].account
		related += 1
	} else if raw.reader_grant != "" || raw.reader_account != "" {return {}, false}
	if row.product == .Ads {
		result.developer_account = raw.related[related].account
		related += 1
	}
	if row.shape == .Link {
		result.lookup_developer_account = raw.related[related].account
		related += 1
	}
	if int(raw.related_count) != related {return {}, false}
	for entry, i in raw.related {
		if i < related {
			name := spec.LOOKUP_GRANT if row.shape == .Link && i == 2 else row.name
			if entry.operation != name {return {}, false}
		} else if entry != {} {return {}, false}
	}
	if !spec.rights_valid(row, view.account, result) {return {}, false}
	if preview || !spec.effects(row) {return result, grant.approval == {}}
	f := spec.unpack(view.operands)
	expected := Social_Assertions{
		customer_id = f[.Customer_Id], resource_name = f[.Resource_Name],
		manager_customer_id = f[.Manager_Customer_Id], client_customer_id = f[.Client_Customer_Id],
	}
	return result, grant.approval.assertions == expected && spec.approval_valid(grant.approval.apply, grant.approval.confirm)
}
