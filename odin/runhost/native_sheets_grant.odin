package runhost

import spec "../connectors/googledocs/spec"
import fp "../flowplan"

@(private)
sheets_selector :: proc(selectors: Service_Selectors, operation, account, apply, confirm: string) -> (Sheets_Grant, bool) {
	id := spec.sheets_resolve(operation)
	path := selectors.read_grant
	selectors_only := selectors
	selectors_only.read_grant = ""
	grant := Sheets_Grant{id, account, apply, confirm, path, path != ""}
	if selectors_only != {} || !sheets_grant_valid(grant) {return {}, false}
	return grant, true
}

@(private)
sheets_grant_valid :: proc(grant: Sheets_Grant) -> bool {
	return grant.has_read == (grant.read_grant != "") && spec.sheets_account(grant.account) &&
	       spec.sheets_input_allowed(spec.sheets_row(grant.operation), grant.read_grant) &&
	       native_approval_fields(spec.identity(grant.operation).effect == .Change, grant.apply, grant.confirm)
}

// Checks typed worker and argv grants against exactly one authored input.
sheets_matches :: proc(grant: ^Sheets_Grant, view: fp.Sheets_View) -> bool {
	return grant != nil && fp.sheets_view_valid(view) && sheets_grant_valid(grant^) &&
	       grant.operation == view.operation && grant.account == view.account &&
	       grant.read_grant == view.options[.Input_File]
}
