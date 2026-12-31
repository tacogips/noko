#+build darwin
package appshell

import "core:mem"
import appmodel "../appmodel"

Author_Panel :: struct {
	title, message, accept, text: string,
	limit: int, // zero for a confirmation without a text view
	editable: bool,
}

view_authoring_enabled :: proc(v: ^View) -> bool {
	return appmodel.hub_authoring(v.shell.model.hub)
}

view_author_folder :: proc(v: ^View, a: mem.Allocator) -> (string, bool) {
	desk := &v.shell.desk
	if !view_presented(v) || desk.author_folder == nil {return "", false}
	return desk.author_folder(desk.user, a)
}

view_author_panel :: proc(v: ^View, request: Author_Panel, a: mem.Allocator) -> (string, bool) {
	desk := &v.shell.desk
	if !view_presented(v) || desk.author_panel == nil {return "", false}
	return desk.author_panel(desk.user, request, a)
}

view_post_authoring :: proc(v: ^View, verb: u8, key: u64, text: string) -> (u64, bool) {
	ticket, ok := appmodel.hub_post_authoring(v.shell.model.hub, v.section, verb, key, text)
	if !ok {v.shell.refused += {v.section}}
	return ticket, ok
}
