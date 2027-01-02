package runhost

import office "../connectors/googledocs/spec"
import fpl "../flowplan"

@(private)
drive_selector :: proc(rights: Service_Selectors, operation, account, apply, confirm: string) -> (Drive_Grant, bool) {
	id: office.ID
	for candidate in office.ID {
		row := office.identity(candidate)
		if row.product == .Drive && row.suffix == operation {id = candidate; break}
	}
	grant := Drive_Grant{
		operation = id, account = account, apply = apply, confirm = confirm,
		read_grant = rights.read_grant, create_grant = rights.create_grant, overwrite_grant = rights.overwrite_grant,
		has_read = rights.read_grant != "", has_create = rights.create_grant != "", has_overwrite = rights.overwrite_grant != "",
	}
	if !drive_grant_valid(grant) || !native_approval_fields(office.identity(id).effect == .Change, apply, confirm) {
		return {}, false
	}
	return grant, true
}

@(private)
drive_grant_valid :: proc(g: Drive_Grant) -> bool {
	row := office.drive_row(g.operation)
	allowed := row.required + row.optional
	if row.group == "" || !office.drive_account(g.account) ||
	   g.has_read != (.Input in row.required) ||
	   g.has_read != (g.read_grant != "") || g.has_create != (g.create_grant != "") ||
	   g.has_overwrite != (g.overwrite_grant != "") {return false}
	if g.has_read && !office.drive_path(g.read_grant) {return false}
	if g.has_create && (.Output not_in allowed || !office.drive_path(g.create_grant)) {return false}
	return !g.has_overwrite || g.has_create && g.overwrite_grant == g.create_grant
}

// Also used for review, which precedes issuance of apply and confirm.
drive_rights_match :: proc(g: Drive_Grant, view: fpl.Drive_View) -> bool {
	if !fpl.drive_view_valid(view) || !drive_grant_valid(g) ||
	   g.operation != view.operation || g.account != view.account {return false}
	selection_view := view
	selection := fpl.drive_selection(&selection_view)
	input, output: string
	overwrite := false
	for arg in selection.operands {
		#partial switch arg.option {
		case .Input: input = arg.value
		case .Output: output = arg.value
		case .Overwrite: overwrite = arg.flag
		}
	}
	return g.read_grant == input && g.create_grant == output && g.has_overwrite == overwrite
}

@(private)
drive_matches :: proc(g: ^Drive_Grant, view: fpl.Drive_View) -> bool {
	return g != nil && drive_rights_match(g^, view) &&
	       native_approval_fields(office.identity(view.operation).effect == .Change, g.apply, g.confirm)
}
