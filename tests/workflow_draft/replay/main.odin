package main

// ITF replay of odin/webeditor/drafts.qnt on the public draft store.
// Usage: replay [omit-one] TRACE... Each step is performed from `op`, `inSlot`,
// `inRev` and `inGood` alone. After every step, the model's init included, `out`
// the store's age, and the state, live flag, age and revision of both slots are
// compared. A trace
// counts only when every row was compared; `omit-one` is the gate's control of
// that count and leaves one comparison of the first trace out. Naming the
// expected revision of a step and the id of an admitted draft must ask the
// temporary allocator for nothing, or the row diverges at "temporary". A model revision maps to the production
// revision seen when it first appeared, and two model revisions never share
// one. The first divergence prints "MISMATCH <trace> row <n> field <name>" and
// exits 1. Bad input exits 2.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"

import we "../../../odin/webeditor"

SLOTS :: 2
TURNS :: 1
// Model revisions are small: one per step of a witness at most.
REVISIONS :: 64

bad :: proc(path, what: string) -> ! {
	fmt.printfln("DECODE %s %s", path, what)
	os.exit(2)
}

mismatch :: proc(path: string, row: int, field: string) -> ! {
	fmt.printfln("MISMATCH %s row %d field %s", path, row, field)
	os.exit(1)
}

member :: proc(path: string, object: json.Object, key: string) -> json.Value {
	value, ok := object[key]
	if !ok {bad(path, key)}
	return value
}

text :: proc(path: string, object: json.Object, key: string) -> string {
	value, ok := member(path, object, key).(json.String)
	if !ok {bad(path, key)}
	return value
}

flag :: proc(path: string, object: json.Object, key: string) -> bool {
	value, ok := member(path, object, key).(json.Boolean)
	if !ok {bad(path, key)}
	return bool(value)
}

number :: proc(path: string, object: json.Object, key: string) -> int {
	wrapped, ok := member(path, object, key).(json.Object)
	if !ok {bad(path, key)}
	digits, is_text := wrapped["#bigint"].(json.String)
	if !is_text {bad(path, key)}
	parsed, parsed_ok := strconv.parse_i64(digits, 10)
	if !parsed_ok || parsed < -REVISIONS || parsed >= REVISIONS {bad(path, key)}
	return int(parsed)
}

// The model's age of the newest draft or of a slot.
age :: proc(path: string, object: json.Object) -> u64 {
	value := number(path, object, "serial")
	if value < 0 {bad(path, "serial")}
	return u64(value)
}

status_text :: proc(s: we.Status) -> string {
	#partial switch s {
	case .Ok: return "ok"
	case .Conflict: return "conflict"
	case .Unsupported: return "unsupported"
	case .Unavailable: return "unavailable"
	}
	return "other"
}

// Counts the requests made of `inner`.
Counter :: struct {
	inner: mem.Allocator,
	requests: int,
}

counting_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	counter := (^Counter)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed: counter.requests += 1
	}
	return counter.inner.procedure(counter.inner.data, mode, size, alignment, old, old_size, loc)
}

// The id of the `number`th draft of a trace: 32 decimal digits.
draft_id :: proc(number: int) -> (id: we.Token) {
	rest := number
	#reverse for &digit in id {
		digit = u8('0' + rest % 10)
		rest /= 10
	}
	return id
}

// A judged result with a document that no other step uses.
judged :: proc(path: string, good: bool, counter: ^int) -> we.Checked {
	counter^ += 1
	document := fmt.aprintf(`{{"doc":%d}}`, counter^)
	if document == "" {bad(path, "memory")}
	return {state = .Ready if good else .Rejected, document = transmute([]u8)document}
}

// Whether every row was compared. `omitted` is the one row left out, or -1.
replay :: proc(path: string, omitted: int) -> (complete: bool) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {bad(path, "read")}
	defer delete(data)
	document, parse_err := json.parse(data)
	if parse_err != .None {bad(path, "json")}
	defer json.destroy_value(document)
	object, is_object := document.(json.Object)
	if !is_object {bad(path, "root")}
	states, is_array := object["states"].(json.Array)
	if !is_array || len(states) < 2 {bad(path, "states")}

	store: we.Draft_Store
	we.draft_store_init(&store, "team", SLOTS, TURNS, context.allocator)
	defer we.draft_store_destroy(&store)
	seen: [REVISIONS]we.Revision
	known: [REVISIONS]bool
	documents, drafts, compared := 0, 0, 0
	counter := Counter{inner = context.temp_allocator}
	// lifetime: `counter` lives in this frame, and `counting` is only installed in
	// the two scopes below, which end before it does.
	counting := mem.Allocator{counting_proc, &counter}

	for value, row in states {
		state, ok := value.(json.Object)
		if !ok {bad(path, "state")}
		op := text(path, state, "op")
		if (row == 0) != (op == "init") {bad(path, "op order")}
		// What the model's init records; every later step replaces it.
		result := "ok"
		if row > 0 {
			slot := number(path, state, "inSlot")
			expected := "stale"
			wanted := number(path, state, "inRev")
			{
				context.temp_allocator = counting
				// Borrowed: a known slot of `seen` is never written again, and the store
				// only compares it within the call.
				if wanted > 0 && known[wanted] {expected = string(seen[wanted][:])}
			}
			if counter.requests != 0 {mismatch(path, row, "temporary")}
			switch op {
			case "begin":
				got, room := we.draft_room(&store)
				result = status_text(room)
				// Every returned slot is compared, a refusal included: the trace records -1.
				if got != slot {mismatch(path, row, "slot")}
				if room == .Ok {
					if got < 0 || got >= SLOTS {mismatch(path, row, "slot")}
					drafts += 1
					id: we.Token
					{
						context.temp_allocator = counting
						id = draft_id(drafts)
					}
					if counter.requests != 0 {mismatch(path, row, "temporary")}
					we.draft_begin(&store, got, id, "report")
				}
			case "answer", "fail":
				if slot < 0 || slot >= SLOTS {bad(path, "inSlot")}
				checked := we.Checked{state = .Failed, reason = "agent_failed"}
				if op == "answer" {checked = judged(path, flag(path, state, "inGood"), &documents)}
				taken := we.draft_finish(&store, slot, checked)
				if !taken {delete(checked.document)}
				result = "taken" if taken else "ignored"
			case "edit":
				if slot < 0 || slot >= SLOTS {bad(path, "inSlot")}
				checked := judged(path, flag(path, state, "inGood"), &documents)
				status := we.draft_edit(&store, slot, expected, checked)
				if status != .Ok {delete(checked.document)}
				result = status_text(status)
			case "save":
				if slot < 0 || slot >= SLOTS {bad(path, "inSlot")}
				status := we.draft_save_check(&store, slot, expected)
				if status == .Ok {we.draft_saved(&store, slot)}
				result = status_text(status)
			case "discard":
				if slot < 0 || slot >= SLOTS {bad(path, "inSlot")}
				cancel, status := we.draft_discard(&store, slot)
				result = status_text(status)
				if status == .Ok && cancel {result = "cancel"}
			case:
				bad(path, "op")
			}
		}
		if row == omitted {continue}
		if result != text(path, state, "out") {mismatch(path, row, "out")}
		if store.serial != age(path, state) {mismatch(path, row, "store_serial")}
		list, is_list := member(path, state, "slots").(json.Array)
		if !is_list || len(list) != SLOTS {bad(path, "slots")}
		for entry, i in list {
			model, is_slot := entry.(json.Object)
			if !is_slot {bad(path, "slot")}
			d := &store.drafts[i]
			if we.draft_state_text(d.state) != text(path, model, "state") {mismatch(path, row, "state")}
			if d.live != flag(path, model, "live") {mismatch(path, row, "live")}
			// Before the revision, which skips an empty slot.
			if d.serial != age(path, model) {mismatch(path, row, "serial")}
			rev := number(path, model, "rev")
			if rev == 0 {
				if d.revision != {} {mismatch(path, row, "rev")}
				continue
			}
			if rev < 0 {bad(path, "rev")}
			if !known[rev] {
				for other in 0 ..< REVISIONS {
					if known[other] && seen[other] == d.revision {mismatch(path, row, "rev")}
				}
				if d.revision == {} {mismatch(path, row, "rev")}
				seen[rev], known[rev] = d.revision, true
			}
			if seen[rev] != d.revision {mismatch(path, row, "rev")}
		}
		compared += 1
	}
	return compared == len(states)
}

main :: proc() {
	args := os.args[1:]
	omit := len(args) > 0 && args[0] == "omit-one"
	if omit {args = args[1:]}
	if len(args) == 0 {
		fmt.println("usage: replay [omit-one] TRACE...")
		os.exit(2)
	}
	replayed := 0
	for path, i in args {
		if replay(path, 0 if omit && i == 0 else -1) {replayed += 1}
	}
	fmt.printfln("replayed %d traces", replayed)
}
