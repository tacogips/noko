package runhost

import cal "../connectors/calendar/spec"
import fp "../flowplan"

@(private)
calendar_selector :: proc(rights: Service_Selectors, operation, account, apply, confirm: string) -> (Calendar_Grant, bool) {
	row := cal.get(cal.resolve(operation))
	if rights != {} || row.id == .Invalid || !cal.account_valid(account) ||
	   !native_approval_fields(row.effect != .Read, apply, confirm) {return {}, false}
	return {row.id, account, apply, confirm}, true
}

// Validate typed callers as well as the CLI selector.
calendar_matches :: proc(g: ^Calendar_Grant, v: fp.Calendar_View) -> bool {
	if g == nil || !fp.calendar_view_valid(v) {return false}
	row := cal.get(v.selection.id)
	return g.operation == row.id && g.account == v.account &&
	       native_approval_fields(row.effect != .Read, g.apply, g.confirm)
}
