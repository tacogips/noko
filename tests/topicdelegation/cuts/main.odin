// Drives the guarded store entry with injected publication cuts, runner faults
// and clock faults over a real private board and topic policy. It uses only the
// public store API.
//
// Usage: cuts BOARD TOPICS REQUEST_HEX SIGNATURE_HEX MODE CUT
package main

import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

Control :: struct {
	mode:           string,
	calls, reads:   int,
	prior_deadline: u64,
}

fail :: proc(what: string) -> ! {
	fmt.eprintln("cuts:", what)
	os.exit(2)
}

clock :: proc(ctx: rawptr) -> (u64, bool) {
	c := cast(^Control)ctx
	c.reads += 1
	if c.mode == "clock-fail" {return 0, false}
	if c.reads > 1 && c.mode == "seal-regress" {return 1, true}
	if c.reads > 1 && c.mode == "seal-expired" {return c.prior_deadline, true}
	return u64(posix.time(nil)), true
}

runner :: proc(ctx: rawptr, input: []u8, out: []u8) -> (int, bool) {
	c := cast(^Control)ctx
	c.calls += 1
	switch c.mode {
	case "exit-in-runner": os.exit(7)
	case "runner-fail": return 0, false
	case "wrong-output": return copy(out, "other"), true
	case "hold":
		// Both locks are held here. Report it, then wait for one byte or EOF.
		fmt.eprintln("holding")
		release: [1]u8
		_ = posix.read(posix.FD(0), &release[0], 1)
	}
	return copy(out, input), true
}

open_dir :: proc(path: string) -> i32 {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if i32(fd) < 0 {fail("open")}
	return i32(fd)
}

decode :: proc(text: string) -> []u8 {
	bytes, err := hex.decode(transmute([]u8)text, context.temp_allocator)
	if err != nil {fail("hex")}
	return bytes
}

main :: proc() {
	args := os.args
	if len(args) != 7 {fail("usage")}
	req, ok := wb.request_parse(decode(args[3]))
	if !ok {fail("request")}
	sig: wb.Signature
	raw := decode(args[4])
	if len(raw) != len(sig) {fail("signature")}
	copy(sig[:], raw)
	cut, cok := strconv.parse_int(args[6])
	if !cok {fail("cut")}
	topics := open_dir(args[2])
	defer posix.close(posix.FD(topics))
	dir := open_dir(args[1])
	st, why := store.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	if why != .None {fail("store")}
	defer store.close(st)
	st.cut = cut
	c := Control{mode = args[5], prior_deadline = req.delegation.prior_deadline}
	reply := store.delegation_apply(st, topics, req.version, req, sig, &c, clock, runner, context.allocator)
	fmt.printfln("policy=%v", reply.policy)
	fmt.printfln("reason=%v", reply.result.reason)
	fmt.printfln("changed=%v", reply.result.changed)
	fmt.printfln("calls=%d", c.calls)
	// The same handle must not act again while publication is uncertain.
	if reply.result.reason == .Indeterminate {
		again := store.delegation_apply(st, topics, req.version, req, sig, &c, clock, runner, context.allocator)
		fmt.printfln("again=%v", again.result.reason)
	}
}
