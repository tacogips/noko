package main

import "core:fmt"
import "core:sys/posix"
import "core:time"
import dr "../../directrun"
import lv "../../launchvalues"
import sc "../../serviceclient"

@(private = "file")
submit_stopped :: proc() -> bool {return catalog_serve_stopped() != 0}

// A full or disconnected diagnostic pipe must not extend the wait budget.
@(private = "file")
submit_diagnostic :: proc(code: int, message: string) -> int {
	flags := posix.fcntl(2, .GETFL)
	if flags < 0 || posix.fcntl(2, .SETFL, transmute(posix.O_Flags)flags + {.NONBLOCK}) != 0 {return code}
	buf: [128]u8
	line := fmt.bprintf(buf[:], "noko: run %s\n", message)
	_ = posix.write(2, raw_data(line), uint(len(line)))
	_ = posix.fcntl(2, .SETFL, flags)
	return code
}

@(private)
submit_run :: proc(o: ^dr.Run_Options) -> int {
	ms := o.timeout_ms if o.timeout_ms != 0 else 30_000
	budget := sc.Submit_Budget{deadline = time.tick_add(time.tick_now(), time.Duration(ms) * time.Millisecond), stop = submit_stopped}
	if !catalog_serve_signals_cooperative() {return submit_diagnostic(1, "cannot install signal handlers")}
	defer catalog_serve_signals_restore()
	request := sc.Submit_Request{name = o.positional[0], endpoint = o.values[.Endpoint], json_output = .Output in o.present}
	if .Endpoint not_in o.present {
		selector := [4]string{"--profile-dir", o.values[.Profile_Dir], "--selected", ""}
		tail := selector[:3]
		if .Remote in o.present {
			selector[2], selector[3] = "--remote", o.values[.Remote]
			tail = selector[:]
		}
		saved, err := sc.parse(.Status, tail)
		if err != .None {return submit_diagnostic(2, "invalid saved selection")}
		request.saved = saved
	}
	variables, patches: lv.Document
	defer lv.release(&variables)
	defer lv.release(&patches)
	options, code := load_launch_options(o, {}, &variables, &patches, context.allocator, budget.deadline, budget.stop)
	if sig := catalog_serve_stopped(); sig != 0 {return 128 + int(sig)}
	if time.tick_diff(time.tick_now(), budget.deadline) > 0 {
		if code != 0 {return code}
		if .Node_Patch in o.present && !lv.patch_shape(options.patches) {return launch_option_error(.Invalid)}
	}
	request.options = options
	report := sc.submit(request, budget)
	if report.sent && report.result != .Done && report.result != .Cancelled {
		_ = submit_diagnostic(1, "remote work may continue")
	}
	switch report.result {
	case .Done: return 0
	case .Cancelled: return 1
	case .Timed_Out: return submit_diagnostic(1, "timed_out")
	case .Interrupted: return 128 + int(catalog_serve_stopped())
	case .Usage: return submit_diagnostic(2, "invalid remote launch request or grant")
	case .Stale: return submit_diagnostic(1, "saved launch authority changed or was denied")
	case .Output: return submit_diagnostic(1, "remote result write failed")
	case .Unsupported_Override: return submit_diagnostic(2, "UNSUPPORTED_OVERRIDE")
	case .Autonomy_Not_Available: return submit_diagnostic(1, "AUTONOMY_NOT_AVAILABLE")
	case .Topic_Pool_Not_Enabled: return submit_diagnostic(1, "TOPIC_POOL_NOT_ENABLED")
	case .Graphql_Error: return submit_diagnostic(1, "GraphQL request failed")
	case .Failed, .Invalid: return submit_diagnostic(1, "remote launch failed")
	}
	return 1
}
