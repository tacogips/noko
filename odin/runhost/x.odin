package runhost

import fp "../flowplan"
import auth "../connectors/auth"
import x "../connectors/x/spec"

@(private)
x_hex :: proc(text: string, length: int) -> bool {
	if len(text) != length {return false}
	nonzero := false
	for c in transmute([]u8)text {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
		nonzero = nonzero || c != '0'
	}
	return nonzero
}

// The primary operation and account come from the registered literal node.
// Every secondary or file right outside the row's inventory is rejected.
x_workflow_rights :: proc(view: fp.X_View, grant: ^X_Grant, preview: bool) -> bool {
	operands := view.operands
	if grant == nil || view.version != x.VERSION || fp.x_workflow_row(view.operation).id == 0 ||
	   !auth.valid_name(view.account) || view.account != grant.account || view.operation != grant.operation ||
	   view.operands.id != view.operation || view.choices != {} || grant.choices != {} ||
	   (grant.primary != {} && grant.primary != x.operation_right(view.operation)) ||
	   !x.v1_operands(&operands) {return false}
	r := grant.rights
	if r.related_count != 0 || r.related != {} || r.read != {} || r.create != {} ||
	   r.headers != {} || r.body != {} || r.paid {return false}
	if x.actor_required(view.operation) {
		if !auth.valid_name(r.reader_account) || r.reader_account == view.account || r.reader_grant != "account_me" {return false}
	} else if r.reader_account != "" || r.reader_grant != "" {return false}
	if grant.approval.assertions != {} {return false}
	if preview || x.get(view.operation).effect != .Write {return grant.approval == {}}
	return x_hex(grant.approval.apply, 32) && x_hex(grant.approval.confirm, 64)
}
