package main

import "core:slice"
import "core:strings"
import flowrun "../../flowrun"
import operator "../../operator"
import registry "../../connectors/registry"

// Called by the registered connector help dispatcher before the family legacy
// handlers. An extension request is resolved entirely from static metadata.
@(private)
connector_service_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 {return 0, false}
	if registry.social_family(args[0]) != .Invalid {return connector_social_help(args)}
	prefix: string
	switch args[0] {
	case "wrike": prefix = "noko.connector.wrike."
	case "resend": prefix = "noko.connector.resend."
	case "google-document-ocr": prefix = "noko.connector.google-document-ocr."
	case: return 0, false
	}
	list := len(args) == 3 && args[1] == "--help" && args[2] == "--operations"
	single := len(args) == 4 && args[2] == "--help" && args[3] == "--operation"
	if !list && !single {
		if slice.contains(args[1:], "--help") &&
		   (slice.contains(args[1:], "--operations") || slice.contains(args[1:], "--operation")) {
			return service_error("noko: use FAMILY --help --operations or FAMILY OP --help --operation\n", 2), true
		}
		return 0, false
	}

	storage: [operator.ROOT_BUF_CAP]u8
	used := 0
	for i in 0..<operator.service_count() {
		entry, exists := operator.service_at(i)
		if !exists {return service_error("noko: invalid connector operation table\n", 1), true}
		if !strings.has_prefix(entry.id, prefix) || single && entry.grant_text != args[1] {continue}
		block, fits := operator.render_service(entry.id, storage[used:])
		if !fits {return service_error("noko: connector operation help does not fit\n", 1), true}
		used += len(block)
	}
	if used == 0 {return service_error("noko: unknown connector operation\n", 2), true}
	flowrun.native_ignore_sigpipe()
	return help_write(string(storage[:used])), true
}
