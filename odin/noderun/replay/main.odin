// Replays ITF traces of odin/noderun/model.qnt through the public production
// decisions. Usage: replay TRACE.itf.json...
package main

import nr ".."
import "core:encoding/json"
import "core:fmt"
import "core:os"

State :: struct {
	phase:                                   string,
	supported, unchanged, cancelled, spent:  bool,
	creates:                                 i64,
	outcome:                                 string,
	output:                                  bool,
}

fail :: proc(path: string, step: int, what: string) -> ! {
	fmt.eprintfln("divergence %s step %d: %s", path, step, what)
	os.exit(1)
}

field :: proc(path: string, step: int, o: json.Object, key: string) -> json.Value {
	v, ok := o[key]
	if !ok {
		fail(path, step, key)
	}
	return v
}

text :: proc(path: string, step: int, o: json.Object, key: string) -> string {
	v, ok := field(path, step, o, key).(json.String)
	if !ok {
		fail(path, step, key)
	}
	return v
}

flag :: proc(path: string, step: int, o: json.Object, key: string) -> bool {
	v, ok := field(path, step, o, key).(json.Boolean)
	if !ok {
		fail(path, step, key)
	}
	return v
}

// Quint writes integers as {"#bigint":"N"}.
number :: proc(path: string, step: int, o: json.Object, key: string) -> i64 {
	wrapped, ok := field(path, step, o, key).(json.Object)
	if !ok {
		fail(path, step, key)
	}
	digits := text(path, step, wrapped, "#bigint")
	n: i64
	for c in digits {
		if c < '0' || c > '9' {
			fail(path, step, key)
		}
		n = n * 10 + i64(c - '0')
	}
	return n
}

object :: proc(path: string, step: int, o: json.Object, key: string) -> json.Object {
	v, ok := field(path, step, o, key).(json.Object)
	if !ok {
		fail(path, step, key)
	}
	return v
}

replay :: proc(path: string) {
	data, read_error := os.read_entire_file(path, context.allocator)
	if read_error != nil {
		fail(path, 0, "unreadable")
	}
	root, err := json.parse(data, parse_integers = true)
	if err != .None {
		fail(path, 0, "invalid trace")
	}
	top, ok := root.(json.Object)
	if !ok {
		fail(path, 0, "invalid trace")
	}
	states, sok := field(path, 0, top, "states").(json.Array)
	if !sok || len(states) < 2 {
		fail(path, 0, "no states")
	}
	gate: nr.Gate
	got: State
	for value, step in states {
		row, rok := value.(json.Object)
		if !rok {
			fail(path, step, "row")
		}
		inp := object(path, step, row, "inp")
		want := object(path, step, row, "s")
		op := text(path, step, inp, "op")
		switch op {
		case "start", "recover":
			gate = {}
			got = {phase = "init", unchanged = true, outcome = "none"}
		case "select":
			_, known := nr.builtin_of(text(path, step, inp, "kind"))
			got.phase, got.supported = "selected", known
		case "change":
			got.unchanged = false
		case "cancel":
			got.cancelled = true
		case "consume":
			before := gate.spent
			allowed := nr.admit_create(&gate, {
				selection_supported = got.supported,
				bytes_unchanged = got.unchanged,
				root_unchanged = true,
				no_grant = !flag(path, step, inp, "grant"),
				owner_live = true,
				run_absent = true,
				host_absent = true,
				cancelled = got.cancelled,
			})
			if !before {
				got.phase = "claimed" if allowed else "refused"
			}
			got.spent, got.creates = gate.spent, i64(gate.creates)
		case "reload":
			cause: nr.Cause
			switch text(path, step, inp, "cause") {
			case "succeeded": cause = .Succeeded
			case "failed": cause = .Failed
			case "cancelled": cause = .Cancelled
			}
			stale := flag(path, step, inp, "stale")
			outcome, output := nr.project({
				confirmed = true,
				same_run = true,
				same_definition = true,
				same_revision = !stale,
				same_terminal = true,
				cause = cause,
				output_verified = flag(path, step, inp, "verified"),
			})
			got.phase, got.output = "projected", output
			switch outcome {
			case .Unconfirmed: got.outcome = "unconfirmed"
			case .Completed: got.outcome = "completed"
			case .Failed: got.outcome = "failed"
			case .Cancelled: got.outcome = "cancelled"
			}
		case:
			fail(path, step, "unknown operation")
		}
		if got.phase != text(path, step, want, "phase") {fail(path, step, "phase")}
		if got.supported != flag(path, step, want, "supported") {fail(path, step, "supported")}
		if got.unchanged != flag(path, step, want, "unchanged") {fail(path, step, "unchanged")}
		if got.cancelled != flag(path, step, want, "cancelled") {fail(path, step, "cancelled")}
		if got.spent != flag(path, step, want, "spent") {fail(path, step, "spent")}
		if got.creates != number(path, step, want, "creates") {fail(path, step, "creates")}
		if got.outcome != text(path, step, want, "outcome") {fail(path, step, "outcome")}
		if got.output != flag(path, step, want, "output") {fail(path, step, "output")}
	}
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: replay TRACE.itf.json...")
		os.exit(2)
	}
	for path in os.args[1:] {
		replay(path)
	}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
