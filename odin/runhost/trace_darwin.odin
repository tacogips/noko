#+build darwin
package runhost

// The one place that reads the trace variables, warns and sends. Nothing is
// allocated for a recorder, connected or printed without an address the user
// set.

import "core:fmt"
import "core:os"
import fr "../flowrun"
import tm "../telemetry"
import te "../telemetry/export"

@(private)
TRACE_VARIABLES :: [5]string{
	"OTEL_SDK_DISABLED",
	"NOKO_OTEL_ENDPOINT",
	"OTEL_EXPORTER_OTLP_ENDPOINT",
	"NOKO_OTEL_SERVICE_NAME",
	"NOKO_OTEL_MAX_BUFFER_RECORDS",
}

// Reads the variables and hands them to trace_start. Acts for run, resume and
// continue only. t must stay in place until trace_close.
trace_open :: proc(t: ^Trace, req: Request, platform: ^Platform) {
	t^ = {}
	if !trace_wanted(req.op) {return}
	names := TRACE_VARIABLES
	values: [5]Maybe(string)
	owned: [5]string
	defer for text in owned {delete(text, context.allocator)}
	for name, i in names {
		text, found := os.lookup_env_alloc(name, context.allocator)
		owned[i] = text
		if found {values[i] = text}
	}
	trace_start(t, req, platform, {
		disabled = values[0],
		noko_endpoint = values[1],
		otel_endpoint = values[2],
		service_name = values[3],
		buffer_records = values[4],
	})
}

@(private)
trace_wanted :: proc "contextless" (op: Operation) -> bool {
	#partial switch op {
	case .Run, .Resume, .Continue:
		return true
	}
	return false
}

// Sets platform.trace only when every step worked; every problem leaves the
// run untouched and prints at most one line. env is borrowed for the call.
@(private)
trace_start :: proc(t: ^Trace, req: Request, platform: ^Platform, env: tm.Env) {
	t^ = {}
	if !trace_wanted(req.op) {return}
	tm.config_from(&t.config, env)
	line: [192]u8
	switch t.config.state {
	case .Off:
		return
	case .Bad_Address:
		trace_warn(platform^, fmt.bprintf(line[:], "noko: traces: %s is not a usable address; continuing without traces\n", t.config.source))
		return
	case .Bad_Capacity:
		trace_warn(platform^, "noko: traces: NOKO_OTEL_MAX_BUFFER_RECORDS is not a number from 1 to 2147483647; continuing without traces\n")
		return
	case .On:
	}
	switch te.open(&t.exporter, tm.config_address(&t.config)) {
	case .Invalid:
		trace_warn(platform^, fmt.bprintf(line[:], "noko: traces: %s is not a usable address; continuing without traces\n", t.config.source))
		return
	case .Plain_Remote:
		trace_warn(platform^, fmt.bprintf(line[:], "noko: traces: %s uses plain http to another machine; use https. Continuing without traces\n", t.config.source))
		return
	case .Ok:
	}
	if !tm.recorder_open(&t.recorder, t.config.capacity, operation_name(req.op), req.run_id, context.allocator) {return}
	t.on = true
	platform.trace = &t.recorder
}

// Sends what was recorded, once, and releases the recorder. Call after the
// result was printed. Never changes the result.
trace_close :: proc(t: ^Trace, out: ^Report, platform: Platform) {
	if !t.on {return}
	status, error := trace_outcome(out)
	tm.run_end(&t.recorder, status, error)
	result := te.flush(&t.exporter, &t.recorder, tm.config_service(&t.config), context.allocator)
	line: [192]u8
	if text := te.render_loss(line[:], result); text != "" {
		trace_warn(platform, text)
	}
	tm.recorder_destroy(&t.recorder)
	t.on = false
}

// A failed write is ignored: watching a run must not change its result.
@(private)
trace_warn :: proc(platform: Platform, line: string) {
	_ = platform.write(platform.ctx, fr.Stream.Err, line)
}
