#+build darwin
package runhost

import "core:mem"
import fr "../flowrun"
import rs "../runstate"

Named_Status :: enum u8 {Invalid, Completed, Failed, Cancelled, Timed_Out}

// value borrows a private buffer only during this synchronous call. The writer
// owns delivery diagnostics, including when it returns false.
Named_Write :: #type proc(ctx: rawptr, id: u64, status: Named_Status, kind: Named_Value, value: []u8) -> bool

// lifetime: req's strings and inputs, host, ctx and completed are borrowed
// through return. Only the initiating call gets a capture to confirm.
named_json_main :: proc(req: Request, host: ^Catalog_Host, write: Named_Write, ctx: rawptr, completed: ^bool) -> int {
	fr.native_ignore_sigpipe()
	trace: Trace
	return named_json_run(req, host, write, ctx, completed, native_platform(), &trace)
}

@(private)
named_json_run :: proc(
	req: Request, host: ^Catalog_Host, write: Named_Write, ctx: rawptr, completed: ^bool,
	platform: Platform, trace: ^Trace = nil,
) -> int {
	platform := platform
	out: Report
	// validate_request also enforces the snapshot exclusions for watch,
	// window, prompt, progress and the other step grants.
	if write == nil || !catalog_host_complete(host) || req.op != .Run || !req.has_snapshot ||
	   req.native != {} || req.profile_mode || req.summary ||
	   (req.has_grant && (req.grant.route != .Claude_Code || req.grant.effort_medium ||
	                    req.grant.child_per_dispatch || req.grant.standalone != {})) ||
	   (!req.has_grant && req.grant != {}) || !validate_request(req) {
		out = {verb = "run", op = .Run}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	}

	if trace != nil {trace_open(trace, req, &platform)}
	capture: Named_Commit
	code := execute_catalog(req, host, platform, context.allocator, &out, capture = &capture)
	defer {
		if trace != nil {trace_close(trace, &out, platform)}
		publish_completion(completed, &out)
	}
	return named_json_deliver(req, &out, &capture, code, platform, write, ctx)
}

@(private)
named_json_deliver :: proc(
	req: Request, out: ^Report, capture: ^Named_Commit, code: int, platform: Platform,
	write: Named_Write, ctx: rawptr,
) -> int {
	if out.kind == .Error || out.kind == .Structural_Report || out.has_unknown {
		_ = write_error_line(out, platform)
		if out.cleanup_failed && out.kind != .Error {write_cleanup_line(out, platform)}
		return code
	}
	if out.cleanup_failed {
		write_cleanup_line(out, platform)
		return code
	}
	status := Named_Status.Invalid
	if out.kind == .View_Report && out.view.has_terminal && !out.view.has_pending {
		#partial switch out.view.terminal.cause {
		case .Succeeded: status = .Completed
		case .Failed, .Step_Limit: status = .Failed
		case .Cancelled: status = .Cancelled
		case .Timeout: status = .Timed_Out
		}
	}
	reply: Named_Confirmed
	defer mem.zero_explicit(&reply, size_of(Named_Confirmed))
	if status != .Invalid && capture.valid && named_confirm(req, out, capture, context.allocator, &reply) {
		value_ok := reply.kind == .Absent && reply.n == 0
		if status == .Completed {
			value_ok = (reply.kind == .Text || reply.kind == .Object) && reply.n > 0 && reply.n <= len(reply.bytes)
		}
		if value_ok {
			return code if write(ctx, req.run_id, status, reply.kind, reply.bytes[:reply.n]) else 1
		}
	}
	_ = platform.write(platform.ctx, .Err, "noko: run: result unavailable\n")
	return 1
}
