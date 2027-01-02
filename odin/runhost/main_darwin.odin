#+build darwin
package runhost

// CLI entry installed by cmd/noko for the durable verbs. Pure parsing runs
// first; help and usage touch no store. Production binds the native Darwin
// operations from flowrun; reporting never reruns work.

import statestephost "../statestep/host"
import fr "../flowrun"
import "core:mem"

@(private)
native_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return fr.native_write(stream, data)
}

@(private)
native_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	return fr.native_snapshot(path, a)
}

@(private)
native_arm :: proc(ctx: rawptr) -> bool {
	return fr.native_arm()
}

@(private)
native_disarm :: proc(ctx: rawptr) {
	fr.native_disarm()
}

@(private)
native_signalled :: proc(ctx: rawptr) -> bool {
	return fr.native_signalled()
}

@(private)
native_wait :: proc(ctx: rawptr, ms: u64) {
	fr.native_wait_ms(ms)
}

@(private)
native_now :: proc(ctx: rawptr) -> (u64, bool) {
	when RUNHOST_DRIVER {
		return driver_now_ms(ctx)
	} else {
		return cli_sample({}, fr.native_boot_uuid)
	}
}

@(private)
native_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	when RUNHOST_DRIVER {
		return driver_boot_uuid(ctx)
	} else {
		return fr.native_boot_uuid()
	}
}

@(private)
native_platform :: proc() -> Platform {
	when RUNHOST_DRIVER {
		cut_init()
	}
	return {
		snapshot = native_snapshot,
		write = native_write,
		arm = native_arm,
		disarm = native_disarm,
		signalled = native_signalled,
		wait_ms = native_wait,
		now_ms = native_now,
		boot_uuid = native_boot,
		barrier = driver_barrier_value(),
	}
}

@(private)
driver_barrier_value :: proc() -> proc(ctx: rawptr, point: Barrier_Point) {
	when RUNHOST_DRIVER {
		return driver_barrier
	} else {
		return nil
	}
}

// Native platform for the durable review host. The CLI replaces only the
// snapshot callback so the plan it admitted is the plan the journal seals.
review_native_platform :: proc() -> Platform {
	return native_platform()
}

// One bounded error line for a review report. The write result is returned.
review_write_error :: proc(out: ^Report, platform: Platform) -> bool {
	return write_error_line(out, platform)
}

// verb is one of run/status/cancel/resume; tail is argv after the verb.
process_main :: proc(verb: string, tail: []string, links := statestephost.Route_Link{}, public_native := Native_Adapter{}, completed: ^bool = nil) -> int {
	fr.native_ignore_sigpipe()
	req, kind := parse_request(verb, tail)
	platform := native_platform()
	switch kind {
	case .Help:
		if !platform.write(nil, .Out, help_text(req.op)) {
			out := Report{kind = .Error, verb = verb, op = req.op}
			report_error(&out, "write_failed")
			_ = write_error_line(&out, platform)
			return 1
		}
		return 0
	case .Usage:
		out := Report{kind = .Error, verb = verb, op = req.op}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	case .Ok:
	}
	// The routine catalog callback belongs to the records grant. Native
	// service requests must reach typed validation without a records route.
	if req.state {req.links = links}
	platform.public_native = public_native
	trace: Trace
	trace_open(&trace, req, &platform)
	out: Report
	when RUNHOST_DRIVER {driver_evidence_begin()}
	// Only this entry may observe a historical profile run.
	_ = execute_with(req, platform, context.allocator, &out, nil, true)
	code := render_report(&out, platform, context.allocator)
	when RUNHOST_DRIVER {driver_evidence_end()}
	trace_close(&trace, &out, platform)
	publish_completion(completed, &out)
	return code
}

// Catalog start. req comes from parse_request with has_snapshot set, or from a
// typed caller, and host is the authorized adapter. Both are borrowed for the
// call. Without a snapshot or a complete adapter this is a usage error that
// touches no store. The report is rendered like any other durable run.
catalog_main :: proc(req: Request, host: ^Catalog_Host, public_native := Native_Adapter{}, completed: ^bool = nil) -> int {
	fr.native_ignore_sigpipe()
	platform := native_platform()
	trace: Trace
	trace_open(&trace, req, &platform)
	out: Report
	platform.public_native = public_native
	_ = execute_catalog(req, host, platform, context.allocator, &out)
	code := render_report(&out, platform, context.allocator)
	trace_close(&trace, &out, platform)
	publish_completion(completed, &out)
	return code
}

// `noko workflow model inspect|set ...`: tail is argv after `model`. Sole
// --help per verb prints syntax and examples without touching any store.
model_main :: proc(tail: []string) -> int {
	fr.native_ignore_sigpipe()
	platform := native_platform()
	if len(tail) == 1 && tail[0] == "--help" {
		if !platform.write(nil, .Out, HELP_MODEL_INSPECT) || !platform.write(nil, .Out, HELP_MODEL_SET) {
			return 1
		}
		return 0
	}
	sub := ""
	rest: []string
	if len(tail) > 0 {
		sub = tail[0]
		rest = tail[1:]
	}
	req, kind := parse_model_request(sub, rest)
	switch kind {
	case .Help:
		if !platform.write(nil, .Out, help_text(req.op)) {
			return 1
		}
		return 0
	case .Usage:
		out := Report{kind = .Error, verb = "model"}
		if sub == "inspect" {
			out.verb = "model inspect"
		} else if sub == "set" {
			out.verb = "model set"
		}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	case .Ok:
	}
	out: Report
	_ = execute_model(req, context.allocator, &out)
	return render_report(&out, platform, context.allocator)
}

// status_snapshot reuses the CLI's durable status path without serializing JSON.
status_snapshot :: proc(tail: []string, out: ^Report) -> int {
	return read_status(tail, out, false)
}

// Read-only status for lists. When catalog inputs are unavailable the report
// describes the verified journal and omits compiled plan details.
status_summary :: proc(tail: []string, out: ^Report) -> int {
	return read_status(tail, out, true)
}

@(private = "file")
read_status :: proc(tail: []string, out: ^Report, summary: bool) -> int {
	fr.native_ignore_sigpipe()
	req, kind := parse_request("status", tail)
	if kind != .Ok {return 2}
	req.summary = summary
	return execute(req, native_platform(), context.allocator, out)
}
