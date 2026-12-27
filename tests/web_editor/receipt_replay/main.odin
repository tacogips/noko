package main

// Replay only the recorded inputs. No expected value enters a transition.
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import we "../../../odin/webeditor"

Slot :: struct {
	label, owner: int,
	receipt: we.Receipt,
	sum: we.Revision,
	seal: [we.RECEIPT_SEAL_SIZE]u8,
	sealed: bool,
}

Replay :: struct {
	slots: [2]Slot,
	bytes: [we.RECEIPT_LIMIT]u8,
	readback: we.Receipt,
	status, shown: string,
	projected: int,
	issues, evaluations: int,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(value: json.Value) -> int {
	#partial switch v in value {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			parsed, good := strconv.parse_int(digits)
			if good {return parsed}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer")
}

text :: proc(value: json.Value) -> string {
	v, ok := value.(json.String)
	if !ok {fail("DECODE string")}
	return v
}

flag :: proc(value: json.Value) -> bool {
	v, ok := value.(json.Boolean)
	if !ok {fail("DECODE boolean")}
	return v
}

object :: proc(value: json.Value) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object")}
	return v
}

array :: proc(value: json.Value) -> json.Array {
	v, ok := value.(json.Array)
	if !ok {fail("DECODE array")}
	return v
}

labels := [3]string{
	"r00000000000000000000000000000000",
	"r00000000000000000000000000000001",
	"r00000000000000000000000000000002",
}
steps := [3]string{"choose", "one", "two"}
nodes := [3]string{"pick", "keep", "other"}

status_word :: proc(s: we.Status) -> string {
	_, code := we.status_http(s)
	return code
}

load_snapshot :: proc(r: ^Replay, slot: ^Slot) {
	n, sum, encoded := we.receipt_encode(&slot.receipt, r.bytes[:])
	if !encoded {fail("CODEC encode")}
	decoded, ok := we.receipt_decode(r.bytes[:n], &r.readback)
	if !ok || sum != decoded {fail("CODEC round trip")}
	slot.sum = sum
}

confirm :: proc(r: ^Replay, slot: ^Slot, cut: string) {
	slot.owner = -1
	if cut != "terminal" {
		load_snapshot(r, slot)
		slot.seal = we.receipt_seal(slot.sum)
		slot.sealed = true
	}
}

apply :: proc(r: ^Replay, inp: json.Object) {
	op := text(inp["op"])
	owner := integer(inp["owner"])
	label := integer(inp["label"])
	inode := integer(inp["inode"])
	profile := text(inp["profile"])
	writable := flag(inp["writable"])
	revision := integer(inp["revision"])
	serial := integer(inp["serial"])
	step := integer(inp["step"])
	result := text(inp["result"])
	cut := text(inp["cut"])
	r.status, r.shown, r.projected = "ok", "", -1
	if owner < 0 || owner > 1 || label < 0 || label >= len(labels) || inode < 1 ||
	   step < 0 || step >= len(steps) || serial < 1 {fail("DECODE input domain")}
	if op == "restart" {
		for &slot in r.slots {
			if slot.owner == owner {slot.owner = -1}
		}
		return
	}
	index, free := -1, -1
	for &slot, i in r.slots {
		if slot.label == label {index = i}
		if free < 0 && slot.label < 0 {free = i}
	}
	if op == "start" || op == "read" {
		gate := we.admit_request({"team", writable}, profile, true, op == "start")
		if gate != .Ok {
			r.status = status_word(gate)
			return
		}
	}
	if op == "start" {
		if inode != 1 {
			r.status = status_word(.Unavailable)
			return
		}
		status := we.receipt_admission(index >= 0, free, 0, 2)
		if status == .Ok && revision != 0 {status = .Conflict}
		if status == .Ok && cut == "staging" {status = .Unavailable}
		if status != .Ok {
			r.status = status_word(status)
			return
		}
		slot := &r.slots[free]
		slot.label = label
		slot.receipt.slot = u8(free)
		slot.receipt.label = we.small(labels[label])
		slot.receipt.profile, slot.receipt.source = we.small("team"), we.small("demo")
		slot.receipt.device, slot.receipt.inode = 1, u64(inode)
		slot.receipt.revision = we.copy_revision("team", "demo", nil, u64(revision), nil)
		load_snapshot(r, slot)
		if cut == "rename" {
			r.status = status_word(.Uncertain)
		} else {
			slot.owner = owner
			r.status = "lost" if cut == "reply" else status_word(.Accepted)
		}
		return
	}
	if op == "read" {
		if index < 0 {
			r.status = status_word(.Missing)
			return
		}
		slot := &r.slots[index]
		load_snapshot(r, slot)
		status := we.receipt_binding(&r.readback, index, profile, 1, u64(inode))
		r.status = status_word(status)
		if status != .Ok {return}
		sealed := slot.sealed && we.receipt_seal_matches(slot.seal[:], slot.sum)
		r.shown = we.receipt_state(&r.readback, sealed, slot.owner == owner)
		r.projected = index
		return
	}
	if index < 0 || r.slots[index].owner != owner {
		r.status = status_word(.Conflict)
		return
	}
	slot := &r.slots[index]
	switch op {
	case "issue":
		// Reduce the byte budget independently to the model's two rows.
		used := u64(we.RECEIPT_LIMIT - we.RECEIPT_ROW_MAX - we.REVISION_LEN - 160) +
		        u64(slot.receipt.count) * 160
		if !we.receipt_room(u64(slot.receipt.count), used) {
			r.status = status_word(.Unavailable)
			return
		}
		if !we.receipt_issue(&slot.receipt, u32(serial), u32(step), steps[step], nodes[step]) {
			r.status = status_word(.Conflict)
			return
		}
		r.issues += 1
		if cut == "issue" {slot.owner = -1} else {r.evaluations += 1}
	case "settle":
		outcome := we.Outcome.Failed if result == "fail" else we.Outcome.Succeeded
		end := we.Receipt_End.Open
		switch result {
		case "continue":
		case "success": end = .Succeeded
		case "fail": end = .Failed
		case: fail("DECODE result")
		}
		if !we.receipt_settle(&slot.receipt, u32(serial), outcome, end) {
			r.status = status_word(.Conflict)
			return
		}
		if end != .Open {confirm(r, slot, cut)}
	case "cancel":
		if !we.receipt_stop(&slot.receipt) {
			r.status = status_word(.Conflict)
			return
		}
		confirm(r, slot, cut)
	case: fail("DECODE operation", op)
	}
	load_snapshot(r, slot)
}

equal :: proc(path: string, row: int, field: string, got, want: $T) {
	if got != want {
		fmt.eprintf("MISMATCH %s row %d field %s want %v got %v\n", path, row, field, want, got)
		os.exit(1)
	}
}

field_name :: proc(prefix, field: string) -> string {
	return fmt.tprintf("%s.%s", prefix, field)
}

compare_rows :: proc(path: string, row: int, field: string, receipt: ^we.Receipt, expected: json.Array, projected, sealed: bool) {
	count := int(receipt.count) if receipt != nil else 0
	equal(path, row, field_name(field, "length"), count, len(expected))
	for j in 0 ..< count {
		want := object(expected[j])
		actual := &receipt.rows[j]
		outcome := we.receipt_outcome(receipt, j, sealed) if projected else actual.outcome
		step := int(actual.index)
		equal(path, row, field_name(field, "step"), step, integer(want["step"]))
		equal(path, row, field_name(field, "stepId"), we.text(&actual.step), steps[step])
		equal(path, row, field_name(field, "nodeId"), we.text(&actual.node), nodes[step])
		equal(path, row, field_name(field, "ordinal"), int(actual.serial), integer(want["ordinal"]))
		equal(path, row, field_name(field, "outcome"), we.outcome_text(outcome), text(want["outcome"]))
	}
}

compare :: proc(r: ^Replay, path: string, row: int, expect: json.Object) {
	equal(path, row, "status", r.status, text(expect["status"]))
	equal(path, row, "shown", r.shown, text(expect["shown"]))
	equal(path, row, "issues", r.issues, integer(expect["issues"]))
	equal(path, row, "evaluations", r.evaluations, integer(expect["evaluations"]))
	if r.projected >= 0 {
		slot := &r.slots[r.projected]
		compare_rows(path, row, "projection", &slot.receipt, array(expect["rows"]), true, slot.sealed)
	} else {
		compare_rows(path, row, "projection", nil, array(expect["rows"]), true, false)
	}
	slots := array(expect["slots"])
	equal(path, row, "slots.length", len(r.slots), len(slots))
	end_words := [we.Receipt_End]string{.Open = "open", .Succeeded = "succeeded", .Failed = "failed", .Cancelled = "cancelled"}
	for &slot, i in r.slots {
		want := object(slots[i])
		equal(path, row, "label", slot.label, integer(want["label"]))
		equal(path, row, "owner", slot.owner, integer(want["owner"]))
		equal(path, row, "sealed", slot.sealed, flag(want["sealed"]))
		equal(path, row, "end", end_words[slot.receipt.end], text(want["end"]))
		if slot.label >= 0 {
			revision := we.copy_revision("team", "demo", nil, u64(integer(want["revision"])), nil)
			equal(path, row, "revision", slot.receipt.revision, revision)
			equal(path, row, "inode", slot.receipt.inode, u64(1))
			equal(path, row, "device", slot.receipt.device, u64(1))
			equal(path, row, "profile", we.text(&slot.receipt.profile), "team")
			equal(path, row, "locator", we.text(&slot.receipt.label), labels[slot.label])
		}
		compare_rows(path, row, "history", &slot.receipt, array(want["rows"]), false, slot.sealed)
	}
}

replay :: proc(path: string, r: ^Replay) -> int {
	r^ = {}
	r.status, r.projected = "ok", -1
	for &slot in r.slots {slot.label, slot.owner = -1, -1}
	allocator := context.allocator
	data, err := os.read_entire_file(path, allocator)
	if err != nil {fail("READ", path)}
	defer delete(data, allocator)
	doc, parse := json.parse(data, allocator=allocator)
	if parse != .None {fail("DECODE JSON", path)}
	defer json.destroy_value(doc, allocator)
	rows := array(object(doc)["states"])
	if len(rows) < 2 {fail("DECODE missing rows", path)}
	for value, i in rows {
		row := object(value)
		inp := object(row["inp"])
		op := text(inp["op"])
		if (i == 0) != (op == "init") {fail("DECODE initialization", path)}
		if i != 0 {apply(r, inp)}
		compare(r, path, i, object(row["s"]))
		// The recorded pre-state must be exactly the previous observable state.
		if i == 0 {compare(r, path, i, object(row["prior"]))}
		if i + 1 < len(rows) {compare(r, path, i, object(object(rows[i + 1])["prior"]))}
	}
	return len(rows)
}

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {fail("Missing args")}
	if args[0] == "vectors" {
		for vector in args[1:] {
			parts, err := strings.split(vector, ",", context.allocator)
			if err != nil {fail("READ vector")}
			defer delete(parts)
			if len(parts) != 3 {fail("DECODE vector")}
			count, c := strconv.parse_u64(parts[0])
			used, u := strconv.parse_u64(parts[1])
			if !c || !u || (parts[2] != "true" && parts[2] != "false") {fail("DECODE vector")}
			equal("receipt vectors", 0, vector, we.receipt_room(count, used), parts[2] == "true")
		}
		fmt.println("receipt vectors", len(args) - 1)
		return
	}
	r, err := new(Replay)
	if err != nil {fail("Allocate replay")}
	defer free(r)
	rows := 0
	for path in args {rows += replay(path, r)}
	fmt.printf("receipt replay %d traces %d rows\n", len(args), rows)
}
