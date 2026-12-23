package main

// ITF replay for odin/webworkers/model.qnt. Every row decodes its event from
// `inp`, runs the public production transition and compares the reply, the
// effects, every slot and every snapshot field.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import ww "../../../odin/webworkers"

// The model ceiling and owner. Production hosts keep the u64 maximum.
CEILING :: 2
OWNER :: 1

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(obj: json.Object, key: string) -> int {
	#partial switch v in obj[key] {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			value, parsed := strconv.parse_int(digits)
			if parsed {return value}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", key)
}

text :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key].(json.String)
	if !ok {fail("DECODE string", key)}
	return v
}

flag :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key].(json.Boolean)
	if !ok {fail("DECODE boolean", key)}
	return v
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

array :: proc(value: json.Value, what: string) -> json.Array {
	v, ok := value.(json.Array)
	if !ok {fail("DECODE array", what)}
	return v
}

op_of :: proc(name: string) -> ww.Op {
	switch name {
	case "read": return .Read
	case "write": return .Write
	case "start": return .Start
	case "stop": return .Stop
	case "shutdown": return .Shutdown
	case "spawned": return .Spawned
	case "spawnFailed": return .Spawn_Failed
	case "ready": return .Ready
	case "readyTimeout": return .Ready_Timeout
	case "claim": return .Claim
	case "complete": return .Complete
	case "exit": return .Exit
	case "joined": return .Joined
	}
	fail("DECODE op", name)
}

code_name := [ww.Code]string {
	.Ok          = "ok",
	.Pending     = "pending",
	.Conflict    = "conflict",
	.Forbidden   = "forbidden",
	.Invalid     = "invalid",
	.Unavailable = "unavailable",
	.Stale       = "stale",
}

phase_name := [ww.Phase]string {
	.Stopped  = "stopped",
	.Starting = "starting",
	.Running  = "running",
	.Stopping = "stopping",
}

slot_name := [ww.Slot]string {
	.Free    = "free",
	.Spawned = "spawned",
	.Ready   = "ready",
	.Exited  = "exited",
}

failure_name := [ww.Failure]string {
	.None            = "none",
	.Spawn_Failed    = "spawn_failed",
	.Ready_Timeout   = "ready_timeout",
	.Unexpected_Exit = "unexpected_exit",
}

// The name of the first field that differs from the model, or "".
divergence :: proc(state: ww.State, code: ww.Code, effects: ww.Effects, fields: json.Object) -> string {
	want := object(fields["s"], "s")
	out := object(fields["out"], "out")
	view := object(fields["view"], "view")
	seen := ww.snapshot_of(state)
	if code_name[code] != text(out, "code") {return "code"}
	if effects.spawn != flag(out, "spawn") {return "spawn"}
	if effects.enqueue != flag(out, "enqueue") {return "enqueue"}
	if effects.cancel != flag(out, "cancel") {return "cancel"}
	if seen.enabled != flag(want, "on") {return "on"}
	if int(seen.count) != integer(want, "width") {return "width"}
	if phase_name[seen.phase] != text(want, "phase") {return "phase"}
	if seen.generation != u64(integer(want, "generation")) {return "generation"}
	slots := array(want["slots"], "slots")
	if len(slots) != ww.SLOTS_MAX {fail("DECODE slot count")}
	for slot, i in state.slots {
		name, ok := slots[i].(json.String)
		if !ok {fail("DECODE slot")}
		if slot_name[slot] != name {return "slots"}
	}
	if (seen.queued == 1) != flag(want, "queued") {return "queued"}
	if int(state.claim) != integer(want, "claim") {return "claim"}
	if (seen.completed == 1) != flag(want, "completed") {return "completed"}
	if int(seen.result) != integer(want, "result") {return "result"}
	if failure_name[seen.failure] != text(want, "failure") {return "failure"}
	if int(seen.owned) != integer(view, "owned") {return "owned"}
	if int(seen.live) != integer(view, "live") {return "live"}
	if int(seen.queued) != integer(view, "queued") {return "view.queued"}
	if int(seen.busy) != integer(view, "busy") {return "busy"}
	if int(seen.completed) != integer(view, "completed") {return "view.completed"}
	return ""
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states := array(object(value, "trace")["states"], path)
	if len(states) < 2 {fail("DECODE states", path)}
	state := ww.initial(OWNER, CEILING)
	for entry, row in states {
		fields := object(entry, "state")
		inp := object(fields["inp"], "inp")
		code := ww.Code.Ok
		effects: ww.Effects
		if row == 0 {
			if text(inp, "op") != "init" {fail("DECODE initial op")}
		} else {
			slot := integer(inp, "slot")
			count := integer(inp, "width")
			result := integer(inp, "result")
			generation := integer(inp, "generation")
			if slot < 0 || slot > 255 || count < 0 || count > 255 || result < 0 || generation < -1 {
				fail("DECODE range")
			}
			event := ww.Event {
				op      = op_of(text(inp, "op")),
				owner   = u64(integer(inp, "owner")),
				grant   = flag(inp, "grant"),
				enabled = flag(inp, "on"),
				count   = u8(count),
				// -1 is an old generation that never existed.
				generation = u64(generation) if generation >= 0 else max(u64),
				slot    = u8(slot),
				result  = u32(result),
			}
			state, code, effects = ww.transition(state, event)
		}
		if field := divergence(state, code, effects, fields); field != "" {
			fmt.eprintfln("MISMATCH %s row %d field %s", path, row, field)
			os.exit(1)
		}
	}
}

// Compare the native reservation guard with the proven statement over every
// pair of u8 inputs.
guard :: proc() {
	for owned in 0 ..= 255 {
		for target in 0 ..= 255 {
			after, ok := ww.reserve(u8(owned), u8(target))
			want := owned < target && target >= 1 && target <= 4
			if ok != want || int(after) != (owned + 1 if want else owned) {
				fail("MISMATCH guard")
			}
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay guard | TRACE...")}
	if os.args[1] == "guard" {
		guard()
		fmt.println("guard matches over all u8 pairs")
		return
	}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
