#+build darwin
package macdesk

import "base:intrinsics"
import "core:mem"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

Author_Panel :: struct {
	title, message, accept, text: string,
	limit: int, // zero for a confirmation without a text view
	editable: bool,
}

Path_Kind :: enum u8 {Invalid, File, Folder}

@(private = "file")
Desk_Obj :: ^NS.Object

@(private = "file")
panel_class :: proc(name: cstring) -> Desk_Obj {
	return (Desk_Obj)(ObjC.objc_lookUpClass(name))
}

@(private = "file")
panel_string :: proc(text: string) -> Desk_Obj {
	object := intrinsics.objc_send(Desk_Obj, panel_class("NSString"), "alloc")
	return intrinsics.objc_send(Desk_Obj, object, "initWithBytes:length:encoding:",
		raw_data(text), NS.UInteger(len(text)), NS.UInteger(4))
}

choose_path :: proc(kind: Path_Kind, a: mem.Allocator) -> (string, bool) {
	if kind != .File && kind != .Folder {return "", false}
	file := kind == .File
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	panel := intrinsics.objc_send(Desk_Obj, panel_class("NSOpenPanel"), "openPanel")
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
panel_release :: proc(obj: Desk_Obj) {
	if obj != nil {intrinsics.objc_send(nil, obj, "release")}
}

author_panel :: proc(user: rawptr, request: Author_Panel, a: mem.Allocator) -> (string, bool) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	alert := intrinsics.objc_send(Desk_Obj, panel_class("NSAlert"), "new")
	defer panel_release(alert)
	title, prompt := panel_string(request.title), panel_string(request.message)
	defer panel_release(title)
	defer panel_release(prompt)
	if alert == nil || title == nil || prompt == nil {return "", false}
	intrinsics.objc_send(nil, alert, "setMessageText:", title)
	intrinsics.objc_send(nil, alert, "setInformativeText:", prompt)
	accept, cancel := panel_string(request.accept), panel_string("Cancel")
	defer panel_release(accept)
	defer panel_release(cancel)
	if accept == nil || cancel == nil {return "", false}
	_ = intrinsics.objc_send(Desk_Obj, alert, "addButtonWithTitle:", accept)
	_ = intrinsics.objc_send(Desk_Obj, alert, "addButtonWithTitle:", cancel)
	if request.limit == 0 {
		return "", intrinsics.objc_send(NS.Integer, alert, "runModal") == 1000
	}
	if len(request.text) > request.limit {return "", false}
	scroll := intrinsics.objc_send(Desk_Obj, panel_class("NSScrollView"), "alloc")
	scroll = intrinsics.objc_send(Desk_Obj, scroll, "initWithFrame:", NS.Rect{{0, 0}, {560, 250}})
	defer panel_release(scroll)
	text := intrinsics.objc_send(Desk_Obj, panel_class("NSTextView"), "alloc")
	text = intrinsics.objc_send(Desk_Obj, text, "initWithFrame:", NS.Rect{{0, 0}, {530, 250}})
	defer panel_release(text)
	initial := panel_string(request.text)
	defer panel_release(initial)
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
