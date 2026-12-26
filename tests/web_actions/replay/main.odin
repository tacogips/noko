package main

// ITF replay of odin/webactions/model.qnt. Each row decodes only `input`, runs
// the public production transitions and compares `targets`, `seen` and the
// effect counts. Before each row `prior` must show the slots as they are, and at
// init the empty slots. A row that is no request must show the model's QUIET
// value as `seen`. An input outside the model's domain is refused before use.
// `vectors` mode runs the Lean #guard rows natively.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import wa "../../../odin/webactions"

TOP :: i64(1000)
KEYS :: [?]string{"a:x", "a:y", "b:x", "b:y"}
// The values `step` and the named runs of the model give session and plan.
SESSIONS :: [?]i64{0, 7, 8, 9}
TOP_PLAN :: i64(2)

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

// The first way the model's target differs from the slot's, or "". Every
// generation is decoded before anything is compared. An absent latest command
// is compared too: the model's NOLATEST is the native zero value.
target_difference :: proc(value: json.Value, t: wa.Target) -> string {
	model := object(value, "target")
	generation := version(integer(model, "gen"))
	latest := object(model["latest"], "latest")
	latest_generation := version(integer(latest, "gen"))
	receipt := object(latest["receipt"], "receipt")
	receipt_generation := version(integer(receipt, "gen"))
	if generation != t.generation {return "generation"}
	if text(model, "phase") != phase_names[t.phase] || u64(integer(model, "session")) != t.session ||
	   u64(integer(model, "plan")) != t.plan {
		return "target"
	}
	if flag(latest, "present") != t.latest.present || text(latest, "kind") != kind_names[t.latest.kind] ||
	   latest_generation != t.latest.generation || u64(integer(latest, "session")) != t.latest.session ||
	   !same_receipt(receipt, receipt_generation, t.latest.receipt) {
		return "latest"
	}
	return ""
}

compare_prior :: proc(state: json.Object, slots: ^[4]Slot, at: int) {
	prior := keyed(state, "prior")
	for _, i in KEYS {
		if target_difference(prior[i], slots[i].target) != "" {
			fail("MISMATCH prior", fmt.tprintf("state %d", at))
		}
	}
}

compare :: proc(state: json.Object, slots: ^[4]Slot, at: int) {
	where_ := fmt.tprintf("state %d", at)
	targets := keyed(state, "targets")
	launches, signals, swaps := keyed(state, "launches"), keyed(state, "signals"), keyed(state, "swaps")
	for _, i in KEYS {
		slot := &slots[i]
		switch target_difference(targets[i], slot.target) {
		case "generation": fail("MISMATCH generation", where_)
		case "target": fail("MISMATCH target", where_)
		case "latest": fail("MISMATCH latest", where_)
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

// One decoded `input` of the model, within its domain.
Input :: struct {
	op:                              string,
	key:                             int,
	command:                         wa.Command,
	authority, effected, uncertain: bool,
}

// generation is the decoded `gen` of the row's input command. Every field is
// typed and in range, and a field the model fixes for the operation holds that
// value, before any of them is used.
decode_input :: proc(state: json.Object, generation: u64) -> (given: Input) {
	input := object(state["input"], "input")
	command := object(input["command"], "command")
	given.op = text(input, "op")
	given.key = key_index(text(input, "key"))
	session, plan := integer(command, "session"), integer(command, "plan")
	known := false
	for allowed in SESSIONS {
		if session == allowed {known = true}
	}
	if !known {fail("DECODE domain", "session")}
	if plan < 0 || plan > TOP_PLAN {fail("DECODE domain", "plan")}
	given.command = {
		kind = named(kind_names, text(command, "kind")),
		generation = generation,
		session = u64(session),
		plan = u64(plan),
		existing = flag(command, "existing"),
	}
	given.authority = flag(input, "authority")
	given.effected = flag(input, "effected")
	given.uncertain = flag(input, "uncertain")

	c := given.command
	switch given.op {
	case "request":
		if given.uncertain {fail("DECODE fixed", "uncertain")}
		return
	case "init":
		if given.key != 0 {fail("DECODE fixed", "key")}
		if given.uncertain {fail("DECODE fixed", "uncertain")}
		if c.session != 0 {fail("DECODE fixed", "session")}
	case "seed":
		if given.uncertain {fail("DECODE fixed", "uncertain")}
		if c.session != 0 {fail("DECODE fixed", "session")}
	case "settle":
	case:
		fail("DECODE op", given.op)
	}
	// NOCOMMAND, apart from the session of a settlement, and no flags.
	if c.kind != .Create {fail("DECODE fixed", "kind")}
	if c.generation != 0 {fail("DECODE fixed", "generation")}
	if c.plan != 0 {fail("DECODE fixed", "plan")}
	if c.existing {fail("DECODE fixed", "existing")}
	if given.authority {fail("DECODE fixed", "authority")}
	if given.effected {fail("DECODE fixed", "effected")}
	return
}

apply :: proc(state: json.Object, slots: ^[4]Slot, given: Input, at: int) {
	slot := &slots[given.key]
	switch given.op {
	case "request":
		seen := object(state["seen"], "seen")
		decision := wa.decide(slot.target, given.command, given.authority)
		receipt: wa.Receipt
		slot.target, receipt = wa.commit(slot.target, decision, given.effected)
		if given.effected && !decision.replay {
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
		slot.target, _ = wa.settle(slot.target, given.command.session, given.uncertain)
		quiet(state, at)
	case "seed":
		// Injected test input. No production transition reaches this directly,
		// and the model seeds only an admitted target.
		if slot.target.phase == .Absent {fail("DECODE seed", "absent")}
		slot.target.generation = max(u64)
		quiet(state, at)
	case:
		fail("DECODE op", given.op)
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
		if at == 0 && text(object(state["input"], "input"), "op") != "init" {fail("DECODE init", path)}
		given := decode_input(state, generation)
		if at != 0 && given.op == "init" {fail("DECODE op", given.op)}
		compare_prior(state, &slots, at)
		if at == 0 {
			quiet(state, at)
		} else {
			apply(state, &slots, given, at)
		}
		compare(state, &slots, at)
	}
	fmt.println("replayed", len(states), "states", path[strings.last_index_byte(path, '/') + 1:])
}

// generation,change,expected rows of the Lean #guard list.
vectors :: proc(rows: []string) {
	for row in rows {
		// The three fields are borrowed from row. A further comma stays in the
		// last one, which then is no Boolean.
		first, one, rest := strings.partition(row, ",")
		second, two, expected := strings.partition(rest, ",")
		if one == "" || two == "" || (expected != "true" && expected != "false") {fail("DECODE vector", row)}
		generation, generation_ok := strconv.parse_u64_maybe_prefixed(first)
		change, change_ok := strconv.parse_u64_maybe_prefixed(second)
		if !generation_ok || !change_ok {fail("DECODE vector", row)}
		if wa.version_fits(generation, change) != (expected == "true") {fail("MISMATCH vector", row)}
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
