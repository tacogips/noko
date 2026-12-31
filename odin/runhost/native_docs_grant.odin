package runhost

import spec "../connectors/googledocs/spec"
import fp "../flowplan"

@(private)
docs_selector :: proc(rights: Service_Selectors, operation, account, apply, confirm: string) -> (Docs_Grant, bool) {
	id: spec.ID
	switch operation {
	case "document_get": id = .Document_Get
	case "document_create": id = .Document_Create
	case "document_update": id = .Document_Update
	case: return {}, false
	}
	read := rights.read_grant
	rights := rights
	rights.read_grant = ""
	if rights != {} {return {}, false}
	grant := Docs_Grant{id, account, apply, confirm, read, read != ""}
	if !docs_grant_valid(grant) {return {}, false}
	return grant, true
}

@(private)
docs_grant_valid :: proc(g: Docs_Grant) -> bool {
	row := spec.identity(g.operation)
	return row.product == .Docs && spec.docs_account_valid(g.account) &&
	       native_approval_fields(row.effect == .Change, g.apply, g.confirm) &&
	       (spec.docs_input_path_valid(g.read_grant) && row.effect == .Change if g.has_read else g.read_grant == "")
}

@(private)
docs_matches :: proc(g: ^Docs_Grant, v: fp.Docs_View) -> bool {
	if g == nil || !docs_grant_valid(g^) || !fp.docs_view_valid(v) ||
	   g.operation != v.operation || g.account != v.account {return false}
	path := spec.docs_value(fp.docs_selection(&v), .Json_File)
	return g.read_grant == path && g.has_read == (path != "")
}
