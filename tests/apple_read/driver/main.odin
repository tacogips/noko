// Test driver for `noko apple`: the production reader with a named program in
// place of osascript, a fixed time and, on request, a shorter time limit.
//
// usage: driver <program> <home> <now> <timeout-ms or 0> <noko apple arguments>...
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import apple "../../../odin/connectors/apple"
import web "../../../odin/connectors/web"

// The limit that replaces the reader's own, and the production runner.
Shortened :: struct {
	system: apple.System,
	limit:  time.Duration,
}

shortened: Shortened

die :: proc(what: string) -> ! {
	fmt.eprintln("driver:", what)
	os.exit(70)
}

decode :: proc(body: []u8, content_type: string, allocator: mem.Allocator) -> (string, bool) {
	text, _, _, st := web.decode_body(body, content_type, allocator)
	return text, st == .Ok
}

short_run :: proc(ctx: rawptr, script: string, limits: apple.Run_Limits, out: ^[dynamic]u8) -> (apple.Run_Status, bool) {
	lower := limits
	lower.timeout = shortened.limit
	return shortened.system.run(ctx, script, lower, out)
}

main :: proc() {
	if len(os.args) < 5 {die("usage")}
	now, now_ok := strconv.parse_i64(os.args[3])
	limit, limit_ok := strconv.parse_int(os.args[4])
	if !now_ok || !limit_ok || limit < 0 {die("usage")}
	// lifetime: native outlives system, which is used only below.
	native := apple.Native{program = os.args[1], home = os.args[2]}
	system := apple.native_system(&native, now, decode)
	if limit > 0 {
		shortened = {system, time.Duration(limit) * time.Millisecond}
		system.run = short_run
	}
	out := strings.builder_make()
	code := apple.run(&system, os.args[5:], &out)
	os.write_string(os.stdout, strings.to_string(out))
	os.exit(code)
}
