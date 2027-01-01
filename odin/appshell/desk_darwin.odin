#+build darwin
// The only production binding of Desk: the status item and the resident window
// of Gekko. No check calls it (invariant I9).
package appshell

import "core:mem"
import macdesk "../macdesk"
import status_item "../../vendor/emaki/odin/gekko/status_item"
import window "../../vendor/emaki/odin/gekko/window"

@(private = "file")
attach :: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
	if status_item.begin_accessory() != .Ok {return {}, false}
	handle, result := status_item.attach(spec)
	return handle, result == .Ok
}

@(private = "file")
update :: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {
	return status_item.update(h, spec) == .Ok
}

@(private = "file")
detach :: proc(user: rawptr, h: status_item.Handle) {
	_ = status_item.detach(h)
}

@(private = "file")
poll :: proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
	event, result := status_item.poll(h)
	return event.id, result == .Ok
}

// Main thread only, as the pump itself.
@(private = "file")
last_pump: status_item.Result

@(private = "file")
pump :: proc(user: rawptr, wait_ms: int) -> bool {
	_, result := status_item.pump_once(wait_ms)
	last_pump = result
	return result == .Ok
}

@(private = "file")
pump_error :: proc(user: rawptr) -> status_item.Result {
	return last_pump
}

@(private = "file")
run :: proc(
	user: rawptr,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request,
	data: rawptr,
) -> window.Result {
	return window.run_resident(turn, data)
}

native_desk :: proc() -> Desk {
	return Desk {
		connection_input = macdesk.connection_input,
		passkey = native_passkey_desk,
		attach = attach,
		update = update,
		detach = detach,
		poll = poll,
		pump = pump,
		pump_error = pump_error,
		run = run,
		choose_file = choose_file,
		author_folder = author_folder,
		author_panel = macdesk.author_panel,
		config = {title = "Noko", width = 1380, height = 840, activate = true},
	}
}

@(private = "file")
author_folder :: proc(user: rawptr, a: mem.Allocator) -> (string, bool) {
	return macdesk.choose_path(.Folder, a)
}

@(private = "file")
choose_file :: proc(user: rawptr, purpose: File_Purpose, a: mem.Allocator) -> (string, bool) {
	if purpose != .Definition && purpose != .Agent_Executable {return "", false}
	return macdesk.choose_path(.File, a)
}
