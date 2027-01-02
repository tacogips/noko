// An independent consumer of the two public packages.
package main

import "core:os"
import reg "../../../odin/pluginregistry"
import local "../../../odin/pluginregistry/local"

main :: proc() {
	request, ok := reg.parse_args([]string{"list"})
	if !ok || request.op != .List {os.exit(1)}
	doc, status := reg.decode(`{"records":[],"version":1}`, "/fx/.noko/plugins", context.allocator)
	if status != .Ok {os.exit(1)}
	reg.destroy_document(&doc)
	out := make([dynamic]u8)
	defer delete(out)
	if reg.search("gmail", .Text, &out) != .Ok || string(out[:]) != "gmail\n" {os.exit(1)}
	empty := reg.empty_document(context.allocator)
	defer reg.destroy_document(&empty)
	changed, decided := reg.decide(&empty, reg.Intent{verb = .Unlink, id = "absent"}, false)
	if changed || decided != .Not_Registered {os.exit(1)}
	if !local.handles("install") || local.handles("config") || local.handles("config-dir") {os.exit(1)}
	entry := local.process_main
	if entry == nil {os.exit(1)}
}
