// Offline official plugin metadata. A listed ID says nothing about availability
// or installation.
package pluginregistry

import "core:slice"
import "core:strings"

Binding :: struct {
	plugin, action: string,
}

// The retained bindings of `a5e62e1a`, in the order of `RETAINED` in
// crates/services/noko-plugin/src/catalog/data.rs. Aliased keys repeat a pair.
OFFICIAL_BINDINGS := [29]Binding {
	{"gmail", "read"},
	{"gmail", "read"},
	{"gmail", "draft"},
	{"gmail", "send"},
	{"gmail", "collect"},
	{"gmail", "digest"},
	{"x", "read"},
	{"x", "read"},
	{"x", "collect"},
	{"x", "digest"},
	{"youtube", "read"},
	{"youtube", "collect"},
	{"wrike", "read"},
	{"wrike", "write"},
	{"wrike", "admin"},
	{"google-service", "read"},
	{"google-service", "write"},
	{"google-analytics", "read"},
	{"google-analytics", "write"},
	{"google-analytics", "admin"},
	{"google-documents", "docs-read"},
	{"google-documents", "docs-write"},
	{"google-documents", "sheet-read"},
	{"google-documents", "sheet-write"},
	{"google-documents", "drive-read"},
	{"google-documents", "drive-write"},
	{"notion", "read"},
	{"notion", "write"},
	{"anydoc", "workflow-convert"},
}

// Appends the matching IDs, ascending and unique. The match is a literal
// case-sensitive substring.
search :: proc(query: string, format: Format, out: ^[dynamic]u8) -> Status {
	found: [len(OFFICIAL_BINDINGS)]string
	n := 0
	for binding in OFFICIAL_BINDINGS {
		if strings.contains(binding.plugin, query) {
			found[n] = binding.plugin
			n += 1
		}
	}
	slice.sort(found[:n])
	if format == .Json && !put(out, `{"plugins":[`) {return .Memory}
	written := 0
	for id, i in found[:n] {
		if i > 0 && found[i - 1] == id {continue}
		ok: bool
		if format == .Json {
			ok = (written == 0 || put(out, ",")) && put_string(out, id)
		} else {
			ok = put(out, id) && put(out, "\n")
		}
		if !ok {return .Memory}
		written += 1
	}
	if format == .Json && !put(out, "]}\n") {return .Memory}
	return .Ok
}
