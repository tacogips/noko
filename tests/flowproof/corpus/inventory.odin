package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"

RANDOM_COUNT :: 100
MAX_DIRECTED :: 9
MAX_RANDOM_STATES :: 61 // Initial state plus at most 60 simulation steps.
ITF_SUFFIX :: ".itf.json"

Kind :: enum {Record, Text, Boolean}
Field :: struct {
	name: string,
	kind: Kind,
}
Model :: struct {
	name, source: string,
	runs: []string,
	fields: []Field,
}
MODELS := [?]Model{
	{
		"selection", "tests/flowproof/selection.qnt",
		{"scope_run", "secondary_run", "ticket_run", "storage_run"},
		{{"inp", .Record}, {"saved", .Text}, {"lowered", .Record},
		 {"preview", .Record}, {"observed", .Record},
		 {"draftBeforeSend", .Boolean}, {"previousExact", .Boolean}},
	},
	{
		"publication", "tests/flowproof/publication.qnt",
		{"claim_run", "receipt_run", "pending_run", "staged_run", "committed_run",
		 "partial_run", "stale_run", "draft_run", "created_run"},
		{{"inp", .Record}, {"st", .Record}, {"answer", .Record}},
	},
}

Inventory :: struct {
	model: ^Model,
	named: [MAX_DIRECTED]string,
	random: [RANDOM_COUNT]string,
}

// The slot arrays borrow argv until record_corpus returns.
identify_inventory :: proc(paths: []string, a: mem.Allocator) -> (Inventory, bool) {
	if len(paths) != RANDOM_COUNT + len(MODELS[0].runs) &&
	   len(paths) != RANDOM_COUNT + len(MODELS[1].runs) {
		return {}, failure("expected 100 random traces and all directed runs, got %d arguments", len(paths))
	}
	list: Inventory
	part: string
	for path in paths {
		if path == "" || strings.index_byte(path, 0) >= 0 {
			return {}, failure("invalid trace path %q", path)
		}
		area, name := filepath.split(path)
		producer := filepath.dir(area)
		if !strings.has_suffix(name, ITF_SUFFIX) || producer == area {
			return {}, failure("invalid Raven trace path %q", path)
		}
		parent, clean_err := filepath.clean(producer, a)
		if clean_err != nil {
			return {}, failure("cannot normalize trace path %q: %v", path, clean_err)
		}
		if part == "" do part = parent
		if part != parent {
			return {}, failure("mixed Raven model products at %q", path)
		}
		stem := strings.trim_suffix(name, ITF_SUFFIX)
		switch filepath.base(area) {
		case "random":
			seq, ok := random_sequence(stem)
			if !ok || list.random[seq] != "" {
				return {}, failure("unexpected or duplicate random product %q", path)
			}
			list.random[seq] = path
		case "runs":
			model, slot := directed_slot(stem)
			if model == nil || (list.model != nil && list.model != model) || list.named[slot] != "" {
				return {}, failure("unexpected, mixed or duplicate directed product %q", path)
			}
			list.model = model
			list.named[slot] = path
		case:
			return {}, failure("unexpected Raven trace directory for %q", path)
		}
	}
	if list.model == nil {
		return {}, failure("missing directed products")
	}
	for expected, i in list.model.runs {
		if list.named[i] == "" do return {}, failure("missing directed product %s", expected)
	}
	for path, i in list.random {
		if path == "" do return {}, failure("missing random product %d", i)
	}
	return list, true
}

directed_slot :: proc(name: string) -> (^Model, int) {
	for &model in MODELS {
		for expected, i in model.runs {
			if name == expected do return &model, i
		}
	}
	return nil, 0
}

random_sequence :: proc(name: string) -> (int, bool) {
	if len(name) == 0 || len(name) > 2 || (len(name) == 2 && name[0] == '0') {
		return 0, false
	}
	seq := 0
	for digit in transmute([]byte)name {
		if digit < '0' || digit > '9' do return 0, false
		seq = seq * 10 + int(digit - '0')
	}
	return seq, seq < RANDOM_COUNT
}

// Check the transport envelope and identify the model without judging its transitions.
valid_itf :: proc(data: []byte, model: ^Model, run: string, a: mem.Allocator) -> bool {
	if !utf8.valid_string(string(data)) || strings.index_byte(string(data), 0) >= 0 do return false
	value, err := json.parse(data, .JSON, true, a)
	if err != nil do return false
	doc, is_object := value.(json.Object)
	if !is_object || len(doc) != 3 do return false
	meta, has_meta := doc["#meta"].(json.Object)
	vars, has_vars := doc["vars"].(json.Array)
	states, has_states := doc["states"].(json.Array)
	if !has_meta || !has_vars || !has_states || len(vars) != len(model.fields) || len(states) == 0 {
		return false
	}
	if run == "" && len(states) > MAX_RANDOM_STATES do return false
	source, has_source := meta["source"].(json.String)
	if !has_source || !source_matches(string(source), model.source, run) do return false

	seen: [7]bool
	for variable in vars {
		name, ok := variable.(json.String)
		if !ok do return false
		found := false
		for field, i in model.fields {
			if field.name != string(name) do continue
			if seen[i] do return false
			seen[i], found = true, true
			break
		}
		if !found do return false
	}

	for state, index in states {
		row, row_ok := state.(json.Object)
		if !row_ok || !valid_row(row, index, model) do return false
	}
	return true
}

source_matches :: proc(source, model, run: string) -> bool {
	if source == model do return true
	if run == "" || !strings.has_prefix(source, model) do return false
	tail := source[len(model):]
	if strings.has_prefix(tail, "::") do return tail[2:] == run
	if strings.has_prefix(tail, " ") do return tail[1:] == run
	return false
}

valid_row :: proc(row: json.Object, index: int, model: ^Model) -> bool {
	if len(row) != len(model.fields) + 1 do return false
	meta, has_meta := row["#meta"].(json.Object)
	if !has_meta do return false
	number, has_index := meta["index"].(json.Integer)
	if !has_index || number != json.Integer(index) do return false
	for field in model.fields {
		value, exists := row[field.name]
		if !exists || !field_kind_matches(value, field.kind) || !valid_value(value) do return false
	}
	inp, ok := row["inp"].(json.Object)
	if !ok do return false
	op, has_op := inp["op"].(json.String)
	return has_op && op != "" && ((op == "init") == (index == 0))
}

field_kind_matches :: proc(value: json.Value, kind: Kind) -> bool {
	#partial switch v in value {
	case json.Object:  return kind == .Record
	case json.String:  return kind == .Text
	case json.Boolean: return kind == .Boolean
	}
	return false
}

// These two models serialize records of strings, booleans and integers.
valid_value :: proc(value: json.Value) -> bool {
	#partial switch v in value {
	case json.String, json.Boolean, json.Integer:
		return true
	case json.Object:
		if tag, has_tag := v["#bigint"]; has_tag {
			number, ok := tag.(json.String)
			digits := strings.trim_prefix(string(number), "-")
			if !ok || len(v) != 1 || digits == "" do return false
			for digit in transmute([]byte)digits {
				if digit < '0' || digit > '9' do return false
			}
			return true
		}
		for key, child in v {
			if key == "" || key[0] == '#' || !valid_value(child) do return false
		}
		return true
	}
	return false
}

failure :: proc(format: string, args: ..any) -> bool {
	fmt.eprint("flowproof corpus: ")
	fmt.eprintfln(format, ..args)
	return false
}
