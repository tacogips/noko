package serviceclient

import "core:strconv"
import lv "../launchvalues"

@(private)
SUBMIT_BODY_MAX :: 32768

@(private)
SUBMIT_QUERY :: "mutation Run($input: ExecuteWorkflowInput!, $options: ExecuteWorkflowOptionsInput) { executeWorkflow(input: $input, options: $options) { sessionId status exitCode } }"

@(private)
encode_submit :: proc(w: ^lv.Writer, name: string, options: lv.Options) -> bool {
	lv.write(w, `{"query":`) or_return
	lv.write_text(w, SUBMIT_QUERY) or_return
	lv.write(w, `,"variables":{"input":{"workflowName":`) or_return
	lv.write_text(w, name) or_return
	for field in ([?]struct {key: string, value: lv.Value}{
		{`,"runtimeVariables":`, options.variables},
		{`,"nodePatch":`, options.patches},
	}) {
		if lv.kind(field.value) != .Absent {
			lv.write(w, field.key) or_return
			lv.write_value(w, field.value) or_return
		}
	}
	for field in ([?]struct {key: string, value: u64}{
		{`,"maxSteps":`, u64(options.max_steps)},
		{`,"maxConcurrency":`, u64(options.concurrency)},
		{`,"maxLoopIterations":`, u64(options.loop_iterations)},
		{`,"defaultTimeoutMs":`, options.step_timeout_ms},
	}) {
		if field.value != 0 {
			lv.write(w, field.key) or_return
			buffer: [24]u8
			lv.write(w, strconv.write_uint(buffer[:], field.value, 10)) or_return
		}
	}
	if disable, present := options.disable_guard.?; present {
		lv.write(w, `,"disableDefaultLoopGuard":`) or_return
		lv.write(w, "true" if disable else "false") or_return
	}
	lv.write(w, "}") or_return
	if options.entry != "" {
		lv.write(w, `,"options":{"entryStep":`) or_return
		lv.write_text(w, options.entry) or_return
		lv.write(w, "}") or_return
	}
	return lv.write(w, "}}")
}

@(private)
submit_header :: proc(w: ^lv.Writer, port: u16, length: int, token: string) -> bool {
	lv.write(w, "POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:") or_return
	lv.write_integer(w, i64(port)) or_return
	lv.write(w, "\r\nContent-Type: application/json\r\nContent-Length: ") or_return
	lv.write_integer(w, i64(length)) or_return
	lv.write(w, "\r\nConnection: close\r\nAuthorization: Bearer ") or_return
	lv.write(w, token) or_return
	return lv.write(w, "\r\n\r\n")
}
