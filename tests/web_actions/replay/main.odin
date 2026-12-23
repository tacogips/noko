package main

// ITF replay of odin/webactions/model.qnt. Each row decodes only `input`, runs
// the public production transitions and compares `targets`, `seen` and the
// effect counts. `vectors` mode runs the Lean #guard rows natively.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import wa "../../../odin/webactions"

TOP :: i64(1000)
KEYS :: [?]string{"a:x", "a:y", "b:x", "b:y"}

Slot :: struct {
	target:                    wa.Target,
	launches, signals, swaps: i64,
}

phase_names := [wa.Phase]string {
	.Absent = "absent", .Stopped = "stopped", .Open = "open",
	.Running = "running", .Cancelling = "cancelling", .Frozen = "frozen",
}
kind_names := [wa.Kind]string {
	.Create = "create", .Start = "start", .Stop = "stop", .Run = "run",
	.Cancel = "cancel", .Cancel_Session = "cancel_session", .Reload = "reload",
}
outcome_names := [wa.Outcome]string {
	.Created = "created", .Admitted = "admitted", .Applied = "applied", .Unchanged = "unchanged",
	.Accepted = "accepted", .Forbidden = "forbidden", .Unknown = "unknown",
	.Unknown_Execution = "unknown_execution", .Stale = "stale", .Closed = "closed", .Busy = "busy",
	.Not_Running = "not_running", .Exhausted = "exhausted", .Frozen = "frozen", .Unavailable = "unavailable",
}
effect_names := [wa.Effect]string {
	.None = "none", .Admit = "admit", .Launch = "launch", .Signal = "signal", .Swap = "swap",
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

integer :: proc(obj: json.Object, key: string) -> i64 {
	return number(obj[key], key)
}

number :: proc(value: json.Value, what: string) -> i64 {
	#partial switch v in value {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			parsed, good := strconv.parse_int(digits)
			if good {return i64(parsed)}
		}
	case json.Integer:
		return i64(v)
	}
	fail("DECODE integer", what)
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

// An ITF map with string keys.
entry :: proc(state: json.Object, name, key: string) -> json.Value {
	pairs, ok := object(state[name], name)["#map"].(json.Array)
	if !ok {fail("DECODE map", name)}
	for pair in pairs {
		row, is_row := pair.(json.Array)
		if !is_row || len(row) != 2 {fail("DECODE map row", name)}
		if found, is_text := row[0].(json.String); is_text && found == key {return row[1]}
	}
	fail("DECODE map key", key)
}

count :: proc(state: json.Object, name, key: string) -> i64 {
	return number(entry(state, name, key), name)
}

// Model versions above half of TOP stand for the same distance below max(u64).
version :: proc(model: i64) -> u64 {
	if model > TOP / 2 {return max(u64) - u64(TOP - model)}
	return u64(model)
}

named :: proc(names: [$E]string, value: string) -> E {
	for name, at in names {
		if name == value {return at}
	}
	fail("DECODE name", value)
}

same_receipt :: proc(model: json.Object, got: wa.Receipt) -> bool {
	return text(model, "out") == outcome_names[got.outcome] && version(integer(model, "gen")) == got.generation &&
	       text(model, "phase") == phase_names[got.phase] && u64(integer(model, "session")) == got.session
}

compare :: proc(state: json.Object, slots: ^[4]Slot, at: int) {
	where_ := fmt.tprintf("state %d", at)
	for key, i in KEYS {
		slot := &slots[i]
		model := object(entry(state, "targets", key), "target")
		t := &slot.target
		if version(integer(model, "gen")) != t.generation {fail("MISMATCH generation", where_)}
		if text(model, "phase") != phase_names[t.phase] || u64(integer(model, "session")) != t.session ||
		   u64(integer(model, "plan")) != t.plan {
			fail("MISMATCH target", where_)
		}
		latest := object(model["latest"], "latest")
		if flag(latest, "present") != t.latest.present {fail("MISMATCH latest", where_)}
		if t.latest.present {
			if text(latest, "kind") != kind_names[t.latest.kind] ||
			   version(integer(latest, "gen")) != t.latest.generation ||
			   u64(integer(latest, "session")) != t.latest.session ||
			   !same_receipt(object(latest["receipt"], "receipt"), t.latest.receipt) {
				fail("MISMATCH latest", where_)
			}
		}
		if count(state, "launches", key) != slot.launches || count(state, "signals", key) != slot.signals ||
		   count(state, "swaps", key) != slot.swaps {
			fail("MISMATCH effects", where_)
		}
	}
}

key_index :: proc(key: string) -> int {
	for known, i in KEYS {
		if known == key {return i}
	}
	fail("DECODE key", key)
}

apply :: proc(state: json.Object, slots: ^[4]Slot, at: int) {
	input := object(state["input"], "input")
	seen := object(state["seen"], "seen")
	slot := &slots[key_index(text(input, "key"))]
	command := object(input["command"], "command")
	switch text(input, "op") {
	case "request":
		c := wa.Command {
			kind = named(kind_names, text(command, "kind")),
			generation = version(integer(command, "gen")),
			session = u64(integer(command, "session")),
			plan = u64(integer(command, "plan")),
			existing = flag(command, "existing"),
		}
		decision := wa.decide(slot.target, c, flag(input, "authority"))
		effected := flag(input, "effected")
		receipt: wa.Receipt
		slot.target, receipt = wa.commit(slot.target, decision, effected)
		if effected && !decision.replay {
			#partial switch decision.effect {
			case .Launch: slot.launches += 1
			case .Signal: slot.signals += 1
			case .Swap: slot.swaps += 1
			}
		}
		if !same_receipt(object(seen["receipt"], "receipt"), receipt) ||
		   text(seen, "effect") != effect_names[decision.effect] || flag(seen, "replayed") != decision.replay {
			fail("MISMATCH receipt", fmt.tprintf("state %d", at))
		}
	case "settle":
		slot.target, _ = wa.settle(slot.target, u64(integer(command, "session")), flag(input, "uncertain"))
	case "seed":
		// Injected test input. No production transition reaches this directly.
		slot.target.generation = max(u64)
	case:
		fail("DECODE op", text(input, "op"))
	}
}

replay :: proc(path: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {fail("cannot read trace", path)}
	defer delete(data)
	document, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("cannot parse trace", path)}
	defer json.destroy_value(document)
	states, ok := object(document, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	slots: [4]Slot
	for value, at in states {
		state := object(value, "state")
		if at == 0 {
			if text(object(state["input"], "input"), "op") != "init" {fail("DECODE init", path)}
		} else {
			apply(state, &slots, at)
		}
		compare(state, &slots, at)
	}
	fmt.println("replayed", len(states), "states", path[strings.last_index_byte(path, '/') + 1:])
}

// generation,change,expected rows of the Lean #guard list.
vectors :: proc(rows: []string) {
	for row in rows {
		parts := strings.split(row, ",")
		if len(parts) != 3 {fail("DECODE vector", row)}
		generation, generation_ok := strconv.parse_u64_maybe_prefixed(parts[0])
		change, change_ok := strconv.parse_u64_maybe_prefixed(parts[1])
		if !generation_ok || !change_ok {fail("DECODE vector", row)}
		if wa.version_fits(generation, change) != (parts[2] == "true") {fail("MISMATCH vector", row)}
	}
	fmt.println("vectors", len(rows))
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE... | vectors ROW...")}
	if os.args[1] == "vectors" {
		vectors(os.args[2:])
		return
	}
	for path in os.args[1:] {replay(path)}
}
