#+build darwin
package appshell

import "base:intrinsics"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import window "../../vendor/emaki/odin/gekko/window"

foreign import desk_system "system:System"

@(private)
foreign desk_system {
	@(link_name = "pthread_main_np")
	desk_main_thread :: proc "c" () -> i32 ---
}

@(private)
Desk_Object :: ^NS.Object

@(private)
desk_class :: proc "contextless" (name: cstring) -> Desk_Object {
	return Desk_Object(ObjC.objc_getClass(name))
}

@(private)
desk_string :: proc "contextless" (text: string) -> Desk_Object {
	obj := intrinsics.objc_send(Desk_Object, desk_class("NSString"), "alloc")
	ptr := raw_data(text)
	if len(text) == 0 {ptr = raw_data(string(" "))}
	return intrinsics.objc_send(Desk_Object, obj, "initWithBytes:length:encoding:", ptr, uint(len(text)), uint(4))
}

@(private)
desk_set_text :: proc "contextless" (obj: Desk_Object, selector: cstring, text: string) -> bool {
	value := desk_string(text)
	if value == nil {return false}
	// Selectors are static at the call sites of this helper.
	switch selector {
	case "setStringValue:": intrinsics.objc_send(nil, obj, "setStringValue:", value)
	case "setMessageText:": intrinsics.objc_send(nil, obj, "setMessageText:", value)
	case "setInformativeText:": intrinsics.objc_send(nil, obj, "setInformativeText:", value)
	}
	intrinsics.objc_send(nil, value, "release")
	return true
}

@(private)
desk_form_active: bool // main thread only, including during the modal input turn

@(private)
native_connection_input :: proc(data: rawptr, w: ^window.Window, fields: []Connection_Field) -> bool {
	if desk_main_thread() != 1 || w == nil || window.native_window(w) == nil || desk_form_active || len(fields) == 0 || len(fields) > 11 {return false}
	desk_form_active = true
	defer desk_form_active = false
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	alert := intrinsics.objc_send(Desk_Object, desk_class("NSAlert"), "new")
	if alert == nil {return false}
	defer intrinsics.objc_send(nil, alert, "release")
	if !desk_set_text(alert, "setMessageText:", "Connection settings") ||
	   !desk_set_text(alert, "setInformativeText:", "Enter the values from the local service configuration. Use a private delivery reference.") {return false}
	height := f64(len(fields) * 28)
	frame := NS.Rect{size = {580, height}}
	pane := intrinsics.objc_send(Desk_Object, desk_class("NSView"), "alloc")
	pane = intrinsics.objc_send(Desk_Object, pane, "initWithFrame:", frame)
	if pane == nil {return false}
	defer intrinsics.objc_send(nil, pane, "release")
	editors: [11]Desk_Object
	for &field, index in fields {
		if field.n < 0 || field.n > len(field.bytes) {return false}
		top := height - f64(index * 28) - 24
		label := desk_string(field.label)
		if label == nil {return false}
		caption := intrinsics.objc_send(Desk_Object, desk_class("NSTextField"), "labelWithString:", label)
		intrinsics.objc_send(nil, label, "release")
		if caption == nil {return false}
		intrinsics.objc_send(nil, caption, "setFrame:", NS.Rect{origin = {0, top}, size = {172, 22}})
		intrinsics.objc_send(nil, pane, "addSubview:", caption)
		edit := intrinsics.objc_send(Desk_Object, desk_class("NSTextField"), "alloc")
		edit = intrinsics.objc_send(Desk_Object, edit, "initWithFrame:", NS.Rect{origin = {174, top}, size = {403, 24}})
		if edit == nil {return false}
		intrinsics.objc_send(nil, pane, "addSubview:", edit)
		intrinsics.objc_send(nil, edit, "release")
		if !desk_set_text(edit, "setStringValue:", string(field.bytes[:field.n])) {return false}
		if index > 0 {intrinsics.objc_send(nil, editors[index-1], "setNextKeyView:", edit)}
		editors[index] = edit
	}
	intrinsics.objc_send(nil, editors[len(fields)-1], "setNextKeyView:", editors[0])
	intrinsics.objc_send(nil, alert, "setAccessoryView:", pane)
	titles := [?]string{"Review", "Cancel"}
	for title in titles {
		label := desk_string(title)
		if label == nil {return false}
		_ = intrinsics.objc_send(Desk_Object, alert, "addButtonWithTitle:", label)
		intrinsics.objc_send(nil, label, "release")
	}
	host := intrinsics.objc_send(Desk_Object, alert, "window")
	intrinsics.objc_send(nil, host, "setInitialFirstResponder:", editors[0])
	if intrinsics.objc_send(int, alert, "runModal") != 1000 {return false}
	accepted: [11]Connection_Field
	for &field, index in accepted[:len(fields)] {
		text := intrinsics.objc_send(Desk_Object, editors[index], "stringValue")
		n := intrinsics.objc_send(uint, text, "lengthOfBytesUsingEncoding:", uint(4))
		if n > uint(len(field.bytes)) {return false}
		utf := intrinsics.objc_send(cstring, text, "UTF8String")
		if utf == nil || uint(len(string(utf))) != n || strings.contains_any(string(utf), "\r\n") {return false}
		field.n = copy(field.bytes[:], string(utf))
	}
	for &field, i in fields {
		field.bytes, field.n = accepted[i].bytes, accepted[i].n
	}
	return true
}
