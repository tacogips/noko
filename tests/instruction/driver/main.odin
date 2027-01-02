// An independent consumer of the public send boundary. Its own runner counts
// every entry in LOG and its hooks inject one fault at a real boundary.
//
//   driver LOG FAULT [send arguments]
//
// FAULT is none, runner-fail, wrong-output, die-in-runner, interrupt-before,
// interrupt-after, clock-fail, clock-late, cut:NAME or die:NAME.
package main

import instruction_store "../../../odin/instruction/store"
import sendcli "../../../odin/sendcli"
import workcli "../../../odin/workcli"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

State :: struct {
	log:   string,
	fault: string,
	ran:   bool,
}

entered :: proc(path: string) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(name, {.CREAT, .WRONLY, .APPEND, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if i32(fd) < 0 {os.exit(3)}
	mark := [1]u8{'x'}
	if posix.write(fd, raw_data(mark[:]), 1) != 1 {os.exit(3)}
	posix.close(fd)
}

runner :: proc(ctx: rawptr, input: string, out: []u8) -> (int, workcli.Literal_Status) {
	s := cast(^State)ctx
	entered(s.log)
	s.ran = true
	switch s.fault {
	case "runner-fail": return 0, .Failed
	case "die-in-runner": posix._exit(87)
	case "wrong-output": return copy(out, "SENTINEL-SUBSTITUTE"), .Ok
	}
	return copy(out, input), .Ok
}

interrupted :: proc(ctx: rawptr) -> bool {
	s := cast(^State)ctx
	return s.fault == "interrupt-before" || (s.fault == "interrupt-after" && s.ran)
}

clock :: proc(ctx: rawptr) -> (u64, bool) {
	s := cast(^State)ctx
	if s.fault == "clock-fail" {return 0, false}
	now := u64(posix.time(nil))
	if s.fault == "clock-late" {now += 1200}
	return now, true
}

cut_of :: proc(name: string) -> (instruction_store.Cut, bool) {
	for c in instruction_store.Cut {
		if fmt.tprintf("%v", c) == name {return c, true}
	}
	return .None, false
}

main :: proc() {
	// Exit only after run has returned, so its deferred cleanup always happens.
	os.exit(run(os.args))
}

run :: proc(args: []string) -> int {
	if len(args) < 3 {return 3}
	state := State{log = args[1], fault = args[2]}
	options: instruction_store.Options
	colon := strings.index_byte(state.fault, ':')
	if colon >= 0 {
		cut, known := cut_of(state.fault[colon + 1:])
		if !known {return 3}
		options = {cut = cut, die = state.fault[:colon] == "die"}
	}
	request, parsed := sendcli.parse(args[3:])
	if !parsed {return 2}
	reply := new(sendcli.Reply)
	defer free(reply)
	hooks := sendcli.Hooks{ctx = &state, runner = runner, interrupted = interrupted, clock = clock, options = options}
	sendcli.execute(&request, hooks, reply)
	out := strings.builder_make()
	err := strings.builder_make()
	defer strings.builder_destroy(&out)
	defer strings.builder_destroy(&err)
	code := sendcli.render(reply, request.format, &out, &err)
	fmt.print(strings.to_string(out))
	fmt.eprint(strings.to_string(err))
	return code
}
