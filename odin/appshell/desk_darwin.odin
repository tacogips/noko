#+build darwin
// The only production binding of Desk: the status item and the resident window
// of Gekko. No check calls it (invariant I9).
package appshell

import "base:intrinsics"
import "core:mem"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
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
		connection_input = native_connection_input,
		passkey = {
			available = native_passkey_available, start = native_passkey_start,
			ready = native_passkey_ready, take = native_passkey_take, cancel = native_passkey_cancel,
		},
		attach = attach,
		update = update,
		detach = detach,
		poll = poll,
		pump = pump,
		pump_error = pump_error,
		run = run,
		choose_file = choose_file,
		author_folder = author_folder,
		author_panel = author_panel,
		config = {title = "Noko", width = 1380, height = 840, activate = true},
	}
}

@(private = "file")
Desk_Obj :: ^NS.Object

@(private = "file")
desk_class :: proc(name: cstring) -> Desk_Obj {
	return (Desk_Obj)(ObjC.objc_lookUpClass(name))
}

@(private = "file")
desk_string :: proc(text: string) -> Desk_Obj {
	object := intrinsics.objc_send(Desk_Obj, desk_class("NSString"), "alloc")
	return intrinsics.objc_send(Desk_Obj, object, "initWithBytes:length:encoding:",
		raw_data(text), NS.UInteger(len(text)), NS.UInteger(4))
}

@(private = "file")
author_folder :: proc(user: rawptr, a: mem.Allocator) -> (string, bool) {
	return choose_path(false, a)
}

@(private = "file")
choose_file :: proc(user: rawptr, purpose: File_Purpose, a: mem.Allocator) -> (string, bool) {
	if purpose != .Definition && purpose != .Agent_Executable {return "", false}
	return choose_path(true, a)
}

@(private = "file")
choose_path :: proc(file: bool, a: mem.Allocator) -> (string, bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	panel := intrinsics.objc_send(Desk_Obj, desk_class("NSOpenPanel"), "openPanel")
	if panel == nil {return "", false}
	intrinsics.objc_send(nil, panel, "setCanChooseFiles:", file)
	intrinsics.objc_send(nil, panel, "setCanChooseDirectories:", bool(!file))
	intrinsics.objc_send(nil, panel, "setResolvesAliases:", bool(false))
	intrinsics.objc_send(nil, panel, "setAllowsMultipleSelection:", bool(false))
	intrinsics.objc_send(nil, panel, "setCanCreateDirectories:", bool(false))
	intrinsics.objc_send(nil, panel, "setTreatsFilePackagesAsDirectories:", bool(false))
	if intrinsics.objc_send(NS.Integer, panel, "runModal") != 1 {return "", false}
	url := intrinsics.objc_send(Desk_Obj, panel, "URL")
	if url == nil || !intrinsics.objc_send(bool, url, "isFileURL") {return "", false}
	host := intrinsics.objc_send(Desk_Obj, url, "host")
	if host != nil {
		bytes := intrinsics.objc_send(cstring, host, "UTF8String")
		if bytes == nil || (string(bytes) != "" && string(bytes) != "localhost") {return "", false}
	}
	path := intrinsics.objc_send(cstring, url, "fileSystemRepresentation")
	if path == nil {return "", false}
	text := string(path)
	if len(text) == 0 || len(text) >= 1024 || text[0] != '/' {return "", false}
	out, err := strings.clone(text, a)
	return out, err == nil
}

@(private = "file")
desk_release :: proc(obj: Desk_Obj) {
	if obj != nil {intrinsics.objc_send(nil, obj, "release")}
}

@(private = "file")
author_panel :: proc(user: rawptr, request: Author_Panel, a: mem.Allocator) -> (string, bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	alert := intrinsics.objc_send(Desk_Obj, desk_class("NSAlert"), "new")
	defer desk_release(alert)
	title, prompt := desk_string(request.title), desk_string(request.message)
	defer desk_release(title)
	defer desk_release(prompt)
	if alert == nil || title == nil || prompt == nil {return "", false}
	intrinsics.objc_send(nil, alert, "setMessageText:", title)
	intrinsics.objc_send(nil, alert, "setInformativeText:", prompt)
	accept, cancel := desk_string(request.accept), desk_string("Cancel")
	defer desk_release(accept)
	defer desk_release(cancel)
	if accept == nil || cancel == nil {return "", false}
	_ = intrinsics.objc_send(Desk_Obj, alert, "addButtonWithTitle:", accept)
	_ = intrinsics.objc_send(Desk_Obj, alert, "addButtonWithTitle:", cancel)
	if request.limit == 0 {
		return "", intrinsics.objc_send(NS.Integer, alert, "runModal") == 1000
	}
	if len(request.text) > request.limit {return "", false}
	scroll := intrinsics.objc_send(Desk_Obj, desk_class("NSScrollView"), "alloc")
	scroll = intrinsics.objc_send(Desk_Obj, scroll, "initWithFrame:", NS.Rect{{0, 0}, {560, 250}})
	defer desk_release(scroll)
	text := intrinsics.objc_send(Desk_Obj, desk_class("NSTextView"), "alloc")
	text = intrinsics.objc_send(Desk_Obj, text, "initWithFrame:", NS.Rect{{0, 0}, {530, 250}})
	defer desk_release(text)
	initial := desk_string(request.text)
	defer desk_release(initial)
	if scroll == nil || text == nil || initial == nil {return "", false}
	intrinsics.objc_send(nil, scroll, "setHasVerticalScroller:", bool(true))
	intrinsics.objc_send(nil, text, "setRichText:", bool(false))
	intrinsics.objc_send(nil, text, "setAutomaticQuoteSubstitutionEnabled:", bool(false))
	intrinsics.objc_send(nil, text, "setAutomaticDashSubstitutionEnabled:", bool(false))
	intrinsics.objc_send(nil, text, "setAutomaticTextReplacementEnabled:", bool(false))
	intrinsics.objc_send(nil, text, "setAutomaticSpellingCorrectionEnabled:", bool(false))
	intrinsics.objc_send(nil, text, "setEditable:", request.editable)
	intrinsics.objc_send(nil, text, "setString:", initial)
	intrinsics.objc_send(nil, scroll, "setDocumentView:", text)
	intrinsics.objc_send(nil, alert, "setAccessoryView:", scroll)
	if intrinsics.objc_send(NS.Integer, alert, "runModal") != 1000 {return "", false}
	if !request.editable {return "", true}
	value := intrinsics.objc_send(Desk_Obj, text, "string")
	if value == nil {return "", false}
	n := intrinsics.objc_send(NS.UInteger, value, "lengthOfBytesUsingEncoding:", NS.UInteger(4))
	if n == 0 || n > NS.UInteger(request.limit) {return "", false}
	bytes := intrinsics.objc_send([^]u8, value, "UTF8String")
	if bytes == nil {return "", false}
	out, err := make([]u8, int(n), a)
	if err != nil {return "", false}
	copy(out, bytes[:int(n)])
	return string(out), true
}
