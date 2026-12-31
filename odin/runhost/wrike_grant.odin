package runhost

import "core:strings"
import spec "../connectors/wrike/spec"
import fpl "../flowplan"

Native_Wrike_Grant :: struct {
	operation: spec.ID,
	account, apply, confirm: string,
	create_grant, reader_account, reader_grant: string,
}

native_wrike_selector :: proc(selector, apply, confirm: string) -> (Native_Wrike_Grant, bool) {
	name, sep, account := strings.partition(selector, "@")
	op := fpl.wrike_operation(name)
	if sep == "" || op == .Invalid || !spec.account_name(account) {return {}, false}
	if spec.get(op).role == .Reader {
		if apply != "" || confirm != "" {return {}, false}
	} else if !connector_hex(apply, 32) || !connector_hex(confirm, 64) {return {}, false}
	return {operation = op, account = account, apply = apply, confirm = confirm}, true
}

native_wrike_grant :: proc(g: Native_Wrike_Grant, v: fpl.Wrike_View) -> bool {
	if g.operation != v.operation || g.account != v.account {return false}
	selection, checked := fpl.wrike_selection(v)
	if !checked {return false}
	o := selection.options
	if g.reader_account != o[.Reader] || g.reader_grant != o[.Reader_Grant] {return false}
	if spec.get(g.operation).role == .Reader {
		return g.apply == "" && g.confirm == "" && g.create_grant == o[.Sink_Grant]
	}
	return g.create_grant == "" && connector_hex(g.apply, 32) && connector_hex(g.confirm, 64)
}
