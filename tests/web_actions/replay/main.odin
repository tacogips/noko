package main

// ITF replay of odin/webactions/model.qnt. Each row decodes only `input`, runs
// the public production transitions and compares `targets`, `seen` and the
// effect counts. A row that is no request must show the model's QUIET value as
// `seen`. `vectors` mode runs the Lean #guard rows natively.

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

// The values of one ITF map in the order of KEYS. The map holds exactly those
// keys, each once, in any order.
keyed :: proc(state: json.Object, name: string) -> (values: [len(KEYS)]json.Value) {
	pairs, ok := object(state[name], name)["#map"].(json.Array)
	if !ok {fail("DECODE map", name)}
	seen_keys: [len(KEYS)]bool
	for pair in pairs {
		row, is_row := pair.(json.Array)
		if !is_row || len(row) != 2 {fail("DECODE map row", name)}
		key, is_text := row[0].(json.String)
		at := -1
		for known, i in KEYS {
			if is_text && known == key {at = i}
		}
		if at < 0 {fail("DECODE map foreign key", name)}
		if seen_keys[at] {fail("DECODE map repeated key", name)}
		seen_keys[at], values[at] = true, row[1]
	}
	for present in seen_keys {
		if !present {fail("DECODE map missing key", name)}
	}
	return
}

// Model versions lie in 0 ..= TOP. Those above half of TOP stand for the same
// distance below max(u64).
version :: proc(model: i64) -> u64 {
	if model < 0 || model > TOP {fail("DECODE generation", "bounds")}
	if model > TOP / 2 {return max(u64) - u64(TOP - model)}
	return u64(model)
}

named :: proc(names: [$E]string, value: string) -> E {
	for name, at in names {
		if name == value {return at}
	}
	fail("DECODE name", value)
}

// generation is the decoded `gen` of model.
same_receipt :: proc(model: json.Object, generation: u64, got: wa.Receipt) -> bool {
	return text(model, "out") == outcome_names[got.outcome] && generation == got.generation &&
	       text(model, "phase") == phase_names[got.phase] && u64(integer(model, "session")) == got.session
}

// The model's QUIET: what init, settle and seed show as `seen`.
quiet :: proc(state: json.Object, at: int) {
	seen := object(state["seen"], "seen")
	none := wa.Receipt{outcome = .Created, generation = 0, phase = .Absent, session = 0}
	receipt := object(seen["receipt"], "receipt")
	if !same_receipt(receipt, version(integer(receipt, "gen")), none) || text(seen, "effect") != effect_names[.None] ||
	   flag(seen, "replayed") {
		fail("MISMATCH receipt", fmt.tprintf("state %d", at))
	}
}

compare :: proc(state: json.Object, slots: ^[4]Slot, at: int) {
	where_ := fmt.tprintf("state %d", at)
	targets := keyed(state, "targets")
	launches, signals, swaps := keyed(state, "launches"), keyed(state, "signals"), keyed(state, "swaps")
	for _, i in KEYS {
		slot := &slots[i]
		model := object(targets[i], "target")
		t := &slot.target
		if version(integer(model, "gen")) != t.generation {fail("MISMATCH generation", where_)}
		if text(model, "phase") != phase_names[t.phase] || u64(integer(model, "session")) != t.session ||
		   u64(integer(model, "plan")) != t.plan {
			fail("MISMATCH target", where_)
		}
		latest := object(model["latest"], "latest")
		// Both generations are decoded whether or not there is a latest command.
		latest_generation := version(integer(latest, "gen"))
		receipt := object(latest["receipt"], "receipt")
		receipt_generation := version(integer(receipt, "gen"))
		if flag(latest, "present") != t.latest.present {fail("MISMATCH latest", where_)}
		if t.latest.present {
			if text(latest, "kind") != kind_names[t.latest.kind] ||
			   latest_generation != t.latest.generation ||
			   u64(integer(latest, "session")) != t.latest.session ||
			   !same_receipt(receipt, receipt_generation, t.latest.receipt) {
				fail("MISMATCH latest", where_)
			}
		}
		if number(launches[i], "launches") != slot.launches || number(signals[i], "signals") != slot.signals ||
		   number(swaps[i], "swaps") != slot.swaps {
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

// generation is the decoded `gen` of the row's input command.
apply :: proc(state: json.Object, slots: ^[4]Slot, generation: u64, at: int) {
	input := object(state["input"], "input")
	slot := &slots[key_index(text(input, "key"))]
	command := object(input["command"], "command")
	switch text(input, "op") {
	case "request":
		seen := object(state["seen"], "seen")
		c := wa.Command {
			kind = named(kind_names, text(command, "kind")),
			generation = generation,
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
		shown := object(seen["receipt"], "receipt")
		if !same_receipt(shown, version(integer(shown, "gen")), receipt) ||
		   text(seen, "effect") != effect_names[decision.effect] || flag(seen, "replayed") != decision.replay {
			fail("MISMATCH receipt", fmt.tprintf("state %d", at))
		}
	case "settle":
		slot.target, _ = wa.settle(slot.target, u64(integer(command, "session")), flag(input, "uncertain"))
		quiet(state, at)
	case "seed":
		// Injected test input. No production transition reaches this directly.
		slot.target.generation = max(u64)
		quiet(state, at)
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
		// Decoded on every row, also where no transition uses it.
		command := object(object(state["input"], "input")["command"], "command")
		generation := version(integer(command, "gen"))
		if at == 0 {
			if text(object(state["input"], "input"), "op") != "init" {fail("DECODE init", path)}
			quiet(state, at)
		} else {
			apply(state, &slots, generation, at)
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
