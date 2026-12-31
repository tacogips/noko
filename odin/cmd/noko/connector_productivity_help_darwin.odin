package main

import flowrun "../../flowrun"
import guides "../../guides"

@(private)
connector_productivity_help :: proc(args: []string, registered: bool) -> (int, bool) {
	request := guides.productivity_help_request(args)
	if request == .Pass {return 0, false}
	if request == .Usage {
		return service_error("noko: use FAMILY --help --operations or FAMILY OP --help --operation\n", 2), true
	}
	if !registered {
		return service_error("noko: saved connector help requires a registered family handler\n", 1), true
	}
	operation := ""
	if request == .Operation {
		operation = args[1]
		if operation == "" {
			return service_error("noko: unknown saved connector operation\n", 2), true
		}
	}
	storage: [guides.PRODUCTIVITY_HELP_CAP]u8
	page, status := guides.productivity_help(storage[:], args[0], operation)
	switch status {
	case .Unknown: return service_error("noko: unknown saved connector operation\n", 2), true
	case .No_Space: return service_error("noko: saved connector operation help does not fit\n", 1), true
	case .Ready:
		flowrun.native_ignore_sigpipe()
		return help_write(page), true
	}
	return 1, true
}
