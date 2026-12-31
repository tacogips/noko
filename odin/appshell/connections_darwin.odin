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
	return d.connection_input != nil && d.connection_input(d.user, v.shell.win, fields)
}

connection_services :: proc(v: ^View) -> rawptr {
	return appmodel.hub_env(v.shell.model.hub).connections
}

connection_post :: proc(v: ^View, verb: u8, key: u64, handle: []u8) -> (u64, bool) {
	ticket, ok := appmodel.hub_post_value(v.shell.model.hub, v.section, verb, key, handle)
	if !ok {v.shell.refused += {v.section}}
	return ticket, ok
}

Passkey_Desk :: struct {
	available: proc(rawptr, ^window.Window, string) -> bool,
	start: proc(rawptr, ^window.Window, ^sc.Passkey_Request) -> u64,
	take: proc(rawptr, u64, ^sc.Assertion) -> (sc.Error, bool),
	cancel: proc(rawptr, u64),
}

passkey_available :: proc(v: ^View, origin: string) -> bool {
	d := &v.shell.desk
	return d.passkey.available != nil && d.passkey.available(d.user, v.shell.win, origin)
}

passkey_start :: proc(v: ^View, request: ^sc.Passkey_Request) -> u64 {
	d := &v.shell.desk
	if d.passkey.start == nil || d.passkey.take == nil || d.passkey.cancel == nil {return 0}
	return d.passkey.start(d.user, v.shell.win, request)
}

passkey_take :: proc(v: ^View, ticket: u64, assertion: ^sc.Assertion) -> (sc.Error, bool) {
	d := &v.shell.desk
	return d.passkey.take(d.user, ticket, assertion)
}

passkey_cancel :: proc(v: ^View, ticket: u64) {
	d := &v.shell.desk
	if ticket != 0 && d.passkey.cancel != nil {d.passkey.cancel(d.user, ticket)}
}
