package install

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"
import dd "../../../../odin/desktopdelivery"

@(private)
Site :: struct {path: string, step: int}

@(private)
fail :: proc(site: Site, field: string, expected, actual: any) -> bool {
	fmt.eprintf("%s step=%d field=%s expected=%v actual=%v\n", site.path, site.step, field, expected, actual)
	return false
}

@(private)
same :: proc(site: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(site, field, expected, actual)
}

@(private)
Kind :: enum {None, First, Upgrade, UpgradeSingle, Rollback, Uninstall, UninstallSingle}
@(private)
Mode :: enum {None, Forward, Malformed, Lost, Recovery, Done}
@(private)
Status :: enum {None, Malformed, Preview, Applied, Synced, Lost, Recovery, Recovery_Required, Committed, Unchanged}

@(private)
Observation :: struct {
	trees: [dd.Slot]dd.Tree,
	cleanup: bit_set[dd.Slot],
	journal, receipt, review, sequence: u64,
	root: u64,
	partial: dd.Slot,
	incomplete: bool,
}

@(private)
Effect :: struct {
	effect: dd.Effect,
	src, dst: dd.Slot,
}

@(private)
Event :: struct {
	op: string,
	input: u64,
	observed: Observation,
	effect: Effect,
	status: Status,
}

@(private)
View :: struct {
	kind: Kind,
	seq: u64,
	disk, origin: Observation,
	mode: Mode,
	due: u64,
	undo_crash, entered_swap, partial_commit, repeated: bool,
}

@(private)
object :: proc(site: Site, field: string, value: json.Value, count: int) -> (result: json.Object, success: bool) {
	r, ok := value.(json.Object)
	if !ok || len(r) != count do return nil, fail(site, field, count, value)
	return r, true
}

@(private)
typed :: proc(site: Site, field: string, value: json.Value, $T: typeid) -> (result: T, success: bool) {
	v, ok := value.(T)
	if !ok do return {}, fail(site, field, type_info_of(T), value)
	return v, true
}

@(private)
number :: proc(site: Site, field: string, value: json.Value, limit := max(u64)) -> (result: u64, success: bool) {
	r := object(site, field, value, 1) or_return
	s := typed(site, field, r["#bigint"], json.String) or_return
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {
		return 0, fail(site, field, "canonical unsigned ITF bigint", s)
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' do return 0, fail(site, field, "unsigned decimal digit", s)
	}
	n, ok := strconv.parse_u64(s, 10)
	if !ok || n > limit do return 0, fail(site, field, limit, s)
	return n, true
}

@(private)
slot_of :: proc(site: Site, field: string, value: json.Value) -> (result: dd.Slot, success: bool) {
	r := object(site, field, value, 1) or_return
	if text, ok := r["#bigint"].(json.String); ok && text == "-1" do return .None, true
	n := number(site, field, value, 4) or_return
	return dd.Slot(n + 1), true
}

@(private)
enum_of :: proc(site: Site, field: string, value: json.Value, $T: typeid) -> (result: T, success: bool) {
	s := typed(site, field, value, json.String) or_return
	if item, ok := reflect.enum_from_name(T, s); ok do return item, true
	return {}, fail(site, field, type_info_of(T), s)
}

@(private)
observation_of :: proc(site: Site, field: string, value: json.Value) -> (result: Observation, success: bool) {
	r := object(site, field, value, 4) or_return
	l := object(site, "layout", r["layout"], 6) or_return
	trees := typed(site, "trees", l["trees"], json.Array) or_return
	if !same(site, "trees.length", 5, len(trees)) do return {}, false
	o: Observation
	for item, i in trees {
		t := object(site, "tree", item, 2) or_return
		id := number(site, "tree.id", t["id"], 4) or_return
		pin := number(site, "tree.pin", t["pin"], 99) or_return
		o.trees[dd.Slot(i + 1)] = tree(id, pin)
	}
	set := object(site, "cleanup", l["cleanup"], 1) or_return
	slots := typed(site, "cleanup.#set", set["#set"], json.Array) or_return
	for member in slots {
		slot := slot_of(site, "cleanup.slot", member) or_return
		if slot < .Candidate || slot in o.cleanup do return {}, fail(site, "cleanup.slot", "distinct cleanup slot", slot)
		o.cleanup += {slot}
	}
	o.journal = number(site, "journal", l["journal"], 2) or_return
	o.receipt = number(site, "receipt", l["receipt"], 2) or_return
	o.review = number(site, "review", l["review"], 9) or_return
	o.sequence = number(site, "sequence", l["sequence"]) or_return
	o.root = number(site, "root", r["root"], 2) or_return
	o.partial = slot_of(site, "partial", r["partial"]) or_return
	o.incomplete = typed(site, "incomplete", r["incomplete"], json.Boolean) or_return
	return o, true
}

@(private)
event_of :: proc(site: Site, value: json.Value) -> (result: Event, success: bool) {
	r := object(site, "last", value, 5) or_return
	e: Event
	e.op = typed(site, "last.op", r["op"], json.String) or_return
	e.input = number(site, "last.input", r["input"]) or_return
	e.status = enum_of(site, "last.status", r["status"], Status) or_return
	c := object(site, "last.effect", r["effect"], 3) or_return
	name := typed(site, "last.effect.effect", c["effect"], json.String) or_return
	if name != "None" {
		e.effect.effect = enum_of(site, "last.effect.effect", c["effect"], dd.Effect) or_return
		if e.effect.effect < .Copy_Candidate {
			return {}, fail(site, "last.effect.effect", "physical install effect", name)
		}
	}
	e.effect.src = slot_of(site, "last.effect.src", c["src"]) or_return
	e.effect.dst = slot_of(site, "last.effect.dst", c["dst"]) or_return
	e.observed = observation_of(site, "last.observed", r["observed"]) or_return
	return e, true
}

@(private)
view_of :: proc(site: Site, value: json.Value) -> (result: View, success: bool) {
	r := object(site, "s", value, 10) or_return
	v: View
	v.kind = enum_of(site, "s.kind", r["kind"], Kind) or_return
	v.seq = number(site, "s.seq", r["seq"]) or_return
	v.disk = observation_of(site, "s.disk", r["disk"]) or_return
	v.origin = observation_of(site, "s.origin", r["origin"]) or_return
	v.mode = enum_of(site, "s.mode", r["mode"], Mode) or_return
	v.due = number(site, "s.due", r["due"], 2) or_return
	v.undo_crash = typed(site, "s.undoCrash", r["undoCrash"], json.Boolean) or_return
	v.entered_swap = typed(site, "s.enteredSwap", r["enteredSwap"], json.Boolean) or_return
	v.partial_commit = typed(site, "s.partialCommit", r["partialCommit"], json.Boolean) or_return
	v.repeated = typed(site, "s.repeated", r["repeated"], json.Boolean) or_return
	return v, true
}

@(private)
compare_observation :: proc(site: Site, label: string, expected, actual: Observation) -> bool {
	if expected == actual do return true
	for slot in dd.Slot {
		if expected.trees[slot].id != actual.trees[slot].id {
			return fail(site, fmt.tprintf("%s.trees.%v.id", label, slot), expected.trees[slot].id, actual.trees[slot].id)
		}
		if expected.trees[slot].pin != actual.trees[slot].pin {
			return fail(site, fmt.tprintf("%s.trees.%v.pin", label, slot), expected.trees[slot].pin, actual.trees[slot].pin)
		}
	}
	for name, i in ([5]string{"journal", "receipt", "review", "sequence", "root"}) {
		want := [5]u64{expected.journal, expected.receipt, expected.review, expected.sequence, expected.root}
		got := [5]u64{actual.journal, actual.receipt, actual.review, actual.sequence, actual.root}
		if want[i] != got[i] do return fail(site, fmt.tprintf("%s.%s", label, name), want[i], got[i])
	}
	return same(site, fmt.tprintf("%s.cleanup", label), expected.cleanup, actual.cleanup) &&
	       same(site, fmt.tprintf("%s.partial", label), expected.partial, actual.partial) &&
	       same(site, fmt.tprintf("%s.incomplete", label), expected.incomplete, actual.incomplete)
}

@(private)
read_rows :: proc(site: Site, value: json.Value) -> (result: json.Array, success: bool) {
	root := object(site, "trace", value, 3) or_return
	meta := typed(site, "#meta", root["#meta"], json.Object) or_return
	format := typed(site, "#meta.format", meta["format"], json.String) or_return
	if !same(site, "#meta.format", "ITF", format) do return nil, false
	vars := typed(site, "vars", root["vars"], json.Array) or_return
	if len(vars) != 2 do return nil, fail(site, "vars", "[last, s]", vars)
	for name, i in ([2]string{"last", "s"}) {
		text := typed(site, "vars", vars[i], json.String) or_return
		if !same(site, "vars", name, text) do return nil, false
	}
	rows := typed(site, "states", root["states"], json.Array) or_return
	if len(rows) < 2 do return nil, fail(site, "states.length", "init and at least one action", len(rows))
	return rows, true
}

@(private)
read_trace :: proc(site: Site, allocator: mem.Allocator) -> (result: []u8, success: bool) {
	file, open_error := os.open(site.path)
	if open_error != nil do return nil, fail(site, "trace.open", "readable file", open_error)
	size, size_error := os.file_size(file)
	if size_error != nil || size <= 0 || size > i64(max(int)) {
		closed := os.close(file)
		if closed != nil do return nil, fail(site, "trace.close", os.Error(nil), closed)
		if size_error != nil do return nil, fail(site, "trace.stat", os.Error(nil), size_error)
		return nil, fail(site, "trace.size", "nonempty addressable file", size)
	}
	data, allocated := make([]u8, int(size), allocator)
	if allocated != nil {
		closed := os.close(file)
		if closed != nil do return nil, fail(site, "trace.close", os.Error(nil), closed)
		return nil, fail(site, "trace.allocation", "allocated byte buffer", allocated)
	}
	published := false
	defer if !published do delete(data, allocator)
	read, read_error := os.read_full(file, data)
	tail: [1]u8
	extra, tail_error := os.read(file, tail[:])
	closed := os.close(file)
	if closed != nil do return nil, fail(site, "trace.close", os.Error(nil), closed)
	if read_error != nil do return nil, fail(site, "trace.read", os.Error(nil), read_error)
	if extra != 0 || tail_error != .EOF do return nil, fail(site, "trace.end", "EOF at recorded size", tail_error)
	if !same(site, "trace.read.size", int(size), read) do return nil, false
	published = true
	return data, true
}

// Read the coordinator-selected ITF in the supplied allocator. No trace data
// is retained after the call or used as a native fixture beyond op and input.
check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	site := Site{path, 0}
	data := read_trace(site, allocator) or_return
	defer delete(data, allocator)
	return check_document(site, data, allocator)
}

@(private)
check_document :: proc(site: Site, data: []u8, allocator: mem.Allocator) -> bool {
	site := site
	value, parse_error := json.parse(data, .JSON, true, allocator)
	if parse_error != nil do return fail(site, "trace.json", "strict JSON", parse_error)
	defer json.destroy_value(value, allocator)
	rows := read_rows(site, value) or_return
	model := Replay{disk = fresh_snapshot()}
	if !check_record_bounds(site, allocator) do return false
	for row, i in rows {
		site.step = i
		r := object(site, "row", row, 3) or_return
		meta := object(site, "row.#meta", r["#meta"], 1) or_return
		index := typed(site, "row.#meta.index", meta["index"], json.Integer) or_return
		if !same(site, "row.#meta.index", json.Integer(i), index) do return false
		e := event_of(site, r["last"]) or_return
		v := view_of(site, r["s"]) or_return
		actual := drive(site, &model, e.op, e.input) or_return
		if !compare_row(site, e, v, actual, &model) ||
		   !check_records(site, &model.disk, allocator) { return false }
	}
	return true
}
