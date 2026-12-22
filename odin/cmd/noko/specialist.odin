package main

// The local operation behind a delegated run. It builds one fixed plan with a
// single literal node from the typed text, runs it through flowrun with no
// agent grant and releases plan and result before return.

import flowrun "../../flowrun"
import workcli "../../workcli"
import "core:strings"
import "core:time"

@(private = "file")
SPECIALIST_DEADLINE_MS :: 5000

// The text is data. Every byte is escaped into one JSON string.
@(private = "file")
put_json_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < 0x20:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0xf])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
now_ms :: proc(ctx: rawptr) -> u64 {
	start := cast(^time.Tick)ctx
	return u64(time.duration_milliseconds(time.tick_since(start^)))
}

specialist_runner :: proc(ctx: rawptr, input: string, out: []u8) -> (n: int, status: workcli.Literal_Status) {
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"format":"noko-local-v1","id":"delegated","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":`)
	put_json_string(&b, input)
	strings.write_string(&b, `}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
	plan, code := flowrun.plan_compile(b.buf[:], context.allocator)
	if code != .None {return 0, .Failed}
	defer flowrun.plan_release(&plan)
	start := time.tick_now()
	result := flowrun.run(plan, flowrun.Run_Config{run_id = 1, max_steps = 1, deadline_ms = SPECIALIST_DEADLINE_MS}, flowrun.Host{ctx = &start, now_ms = now_ms}, context.allocator)
	defer flowrun.run_result_release(&result)
	bytes := flowrun.result_bytes(&result)
	if result.code != .None || len(bytes) == 0 || len(bytes) > len(out) {return 0, .Failed}
	return copy(out, bytes), .Ok
}
