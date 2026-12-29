package main

import spec "../../connectors/googleservice/spec"
import flowrun "../../flowrun"
import guides "../../guides"

// The family help is available before connector execution is enabled.
@(private)
connector_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY || args[len(args) - 1] != "--help" {
		return 0, false
	}
	selection, ok := spec.parse(args[1:])
	if !ok || selection.mode != .Help {return 0, false}
	flowrun.native_ignore_sigpipe()
	buffer: [8192]u8
	NOTICE :: "Google Service operations are unavailable in this build. Planned syntax follows.\n\n"
	copy(buffer[:], NOTICE)
	text, fits := guides.google_service_help(buffer[len(NOTICE):], selection.id)
	if !fits {return 1, true}
	return help_write(string(buffer[:len(NOTICE) + len(text)])), true
}
