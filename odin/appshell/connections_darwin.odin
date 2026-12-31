#+build darwin
package appshell

import appmodel "../appmodel"
import sc "../serviceclient"
import window "../../vendor/emaki/odin/gekko/window"

// Form cells hold only operator-supplied public fields. The Desk borrows
// labels and the edit buffer for one main-thread call.
Connection_Field :: struct {
	label: string,
	bytes: [267]u8,
	n: int,
}

connection_input :: proc(v: ^View, fields: []Connection_Field) -> bool {
	d := &v.shell.desk
	return view_current(v) && d.connection_input != nil && d.connection_input(d.user, v.shell.win, fields)
}

connection_services :: proc(v: ^View) -> rawptr {
	return appmodel.hub_env(v.shell.model.hub).connections
}

connection_post :: proc(v: ^View, verb: u8, key: u64, handle: []u8) -> (u64, bool) {
	if !view_current(v) {return 0, false}
	ticket, ok := appmodel.hub_post_value(v.shell.model.hub, v.section, verb, key, handle, v.selection)
	if !ok {v.shell.refused += {v.section}}
	return ticket, ok
}

// Main-thread only. Readiness belongs to a ticket and remains set until take
// or cancel retires it. The provider owns the result until take copies it.
Passkey_Desk :: struct {
	available: proc(rawptr, ^window.Window, string) -> bool,
	start: proc(rawptr, ^window.Window, ^sc.Passkey_Request) -> u64,
	ready: proc(rawptr, u64) -> bool,
	take: proc(rawptr, u64, ^sc.Assertion) -> (sc.Error, bool),
	cancel: proc(rawptr, u64),
}

passkey_available :: proc(v: ^View, origin: string) -> bool {
	d := &v.shell.desk
	return d.passkey.available != nil && d.passkey.available(d.user, v.shell.win, origin)
}

passkey_start :: proc(v: ^View, request: ^sc.Passkey_Request) -> u64 {
	sh := v.shell
	d := &sh.desk
	if !view_current(v) || v.section != sh.active || sh.passkey_ticket != 0 || sh.screens[v.section].passkey_ready == nil ||
	   d.passkey.start == nil || d.passkey.ready == nil || d.passkey.take == nil || d.passkey.cancel == nil {return 0}
	sh.passkey_ticket = d.passkey.start(d.user, sh.win, request)
	if !shell_current(sh) {cancel_passkey(sh)}
	return sh.passkey_ticket
}

passkey_take :: proc(v: ^View, ticket: u64, assertion: ^sc.Assertion) -> (sc.Error, bool) {
	sh := v.shell
	if !view_current(v) || v.section != sh.active || ticket == 0 || ticket != sh.passkey_ticket {return .Stale, true}
	err, ready := sh.desk.passkey.take(sh.desk.user, ticket, assertion)
	if ready {sh.passkey_ticket = 0}
	return err, ready
}

passkey_cancel :: proc(v: ^View, ticket: u64) {
	if v.section == v.shell.active && ticket == v.shell.passkey_ticket {cancel_passkey(v.shell)}
}

@(private)
cancel_passkey :: proc(sh: ^Shell) {
	ticket := sh.passkey_ticket
	if ticket == 0 {return}
	sh.passkey_ticket = 0
	sh.desk.passkey.cancel(sh.desk.user, ticket)
}

@(private)
deliver_passkey :: proc(sh: ^Shell) {
	if !shell_current(sh) {return}
	ticket := sh.passkey_ticket
	if ticket == 0 || !sh.desk.passkey.ready(sh.desk.user, ticket) {return}
	view := view_of(sh, sh.active)
	if sh.screens[sh.active].passkey_ready(sh.states[sh.active], &view, ticket) {sh.dirty = true}
}
