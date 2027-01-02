#+build darwin
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import tc "../../../odin/taskcommand"

custody_nat :: proc(v: json.Value) -> (u64, bool) {
	if n, direct := v.(json.Integer); direct {
		if n < 0 {return 0, false}
		return u64(n), true
	}
	wrapper, object := v.(json.Object)
	if !object || len(wrapper) != 1 {return 0, false}
	text, str := wrapper["#bigint"].(json.String)
	if !str || len(text) == 0 || (len(text) > 1 && text[0] == '0') {return 0, false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
	}
	return strconv.parse_u64(text, 10)
}

custody_equal :: proc(o: json.Object, key: string, actual: $T) -> bool {
	when T == bool {
		expected, ok := o[key].(json.Boolean)
		return ok && expected == actual
	} else when T == string {
		expected, ok := o[key].(json.String)
		return ok && expected == actual
	} else {
		expected, ok := custody_nat(o[key])
		return ok && expected == u64(actual)
	}
}

// Values borrowed from the trace are used only here, after stepping from inp.
custody_difference :: proc(row: json.Object, actual: Custody_Observation, with_successor: bool) -> string {
	w, valid := row["w"].(json.Object)
	if !valid || len(w) != 14 {return "w"}
	a, a_ok := w["a"].(json.Object)
	b, b_ok := w["b"].(json.Object)
	if !a_ok || len(a) != 2 {return "w.a"}
	if !b_ok || len(b) != 2 {return "w.b"}
	if !custody_equal(a, "phase", reflect.enum_string(actual.slots[0].phase)) {return "w.a.phase"}
	if !custody_equal(a, "ticket", actual.slots[0].ticket) {return "w.a.ticket"}
	if !custody_equal(b, "phase", reflect.enum_string(actual.slots[1].phase)) {return "w.b.phase"}
	if !custody_equal(b, "ticket", actual.slots[1].ticket) {return "w.b.ticket"}
	if !custody_equal(w, "last", actual.last) {return "w.last"}
	if !custody_equal(w, "closed", actual.closed) {return "w.closed"}
	if !custody_equal(w, "allowed", actual.allowed) {return "w.allowed"}
	if !custody_equal(w, "starts", actual.starts) {return "w.starts"}
	if !custody_equal(w, "messages", actual.messages) {return "w.messages"}
	if !custody_equal(w, "reports", actual.reports) {return "w.reports"}
	if !custody_equal(w, "version", actual.version) {return "w.version"}
	if !custody_equal(w, "fence", actual.fence) {return "w.fence"}
	if !custody_equal(w, "expired", actual.expired) {return "w.expired"}
	if !custody_equal(w, "cancelled", actual.cancelled) {return "w.cancelled"}
	if !custody_equal(w, "current", actual.current) {return "w.current"}
	if !custody_equal(w, "disposition", reflect.enum_string(actual.disposition)) {return "w.disposition"}

	if !with_successor {return ""}
	s, has_successor := row["s"].(json.Object)
	if !has_successor || len(s) != 14 {return "s"}
	if !custody_equal(s, "permitA", actual.successor.permits[0]) {return "s.permitA"}
	if !custody_equal(s, "permitB", actual.successor.permits[1]) {return "s.permitB"}
	if !custody_equal(s, "winner", actual.successor.winner) {return "s.winner"}
	if !custody_equal(s, "phase", actual.successor.phase) {return "s.phase"}
	if !custody_equal(s, "closed", actual.successor.closed) {return "s.closed"}
	if !custody_equal(s, "spent", actual.successor.spent) {return "s.spent"}
	if !custody_equal(s, "claim", actual.successor.claim) {return "s.claim"}
	if !custody_equal(s, "expired", actual.successor.expired) {return "s.expired"}
	if !custody_equal(s, "entries", actual.successor.entries) {return "s.entries"}
	if !custody_equal(s, "accepted", actual.successor.accepted) {return "s.accepted"}
	if !custody_equal(s, "sends", actual.successor.sends) {return "s.sends"}
	if !custody_equal(s, "version", actual.successor.version) {return "s.version"}
	if !custody_equal(s, "fence", actual.successor.fence) {return "s.fence"}
	if !custody_equal(s, "allowed", actual.successor.allowed) {return "s.allowed"}
	return ""
}

// The core decoder builds maps. Check for duplicate decoded keys first so
// neither a repeated field nor an escaped spelling can hide a contradictory row.
custody_json_value :: proc(t: ^json.Tokenizer, first: json.Token, depth: int, arena: mem.Allocator) -> bool {
	#partial switch first.kind {
	case .String: return json.is_valid_string_literal(first.text, .JSON)
	case .Integer, .Float, .True, .False, .Null: return true
	case .Open_Brace, .Open_Bracket:
	case: return false
	}
	if depth == 32 {return false}
	object := first.kind == .Open_Brace
	end := json.Token_Kind.Close_Brace if object else .Close_Bracket
	item, err := json.get_token(t)
	if err == nil && item.kind == end {return true}
	keys: [32]string
	count := 0
	for err == nil {
		if object {
			if item.kind != .String || !json.is_valid_string_literal(item.text, .JSON) ||
			   count == len(keys) {return false}
			key, unquoted := json.unquote_string(item, .JSON, arena)
			if unquoted != nil {return false}
			for previous in keys[:count] {
				if key == previous {return false}
			}
			keys[count] = key
			count += 1
			colon, sep := json.get_token(t)
			if sep != nil || colon.kind != .Colon {return false}
			item, err = json.get_token(t)
			if err != nil {return false}
		}
		if !custody_json_value(t, item, depth + 1, arena) {return false}
		item, err = json.get_token(t)
		if err != nil {return false}
		if item.kind == end {return true}
		if item.kind != .Comma {return false}
		item, err = json.get_token(t)
	}
	return false
}

Custody_Fault :: struct {
	index: int,
	kind, detail: string,
}

custody_document :: proc(data: []u8) -> (fault: Custody_Fault) {
	source := string(data)
	if !utf8.valid_string(source) || strings.index_byte(source, 0) >= 0 {
		return {0, "DECODE", "invalid JSON encoding"}
	}

	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)
	tokenizer := json.make_tokenizer(source, .JSON, true)
	first, err := json.get_token(&tokenizer)
	if err != nil || !custody_json_value(&tokenizer, first, 0, arena) {
		return {0, "DECODE", "invalid JSON document"}
	}
	last, ended := json.get_token(&tokenizer)
	if ended != .EOF || last.offset != len(data) {
		return {0, "DECODE", "trailing JSON data"}
	}
	document, parsed := json.parse(data, .JSON, true, arena)
	root, object := document.(json.Object)
	if parsed != nil || !object {return {0, "DECODE", "expected an ITF object"}}
	vars, has_vars := root["vars"].(json.Array)
	if !has_vars || (len(vars) != 2 && len(vars) != 3) {return {0, "DECODE", "invalid ITF vars"}}
	with_successor := len(vars) == 3
	seen: bit_set[enum {Input, World, Successor}]
	for value in vars {
		name, named := value.(json.String)
		if !named {return {0, "DECODE", "invalid ITF vars"}}
		switch name {
		case "inp": seen += {.Input}
		case "w": seen += {.World}
		case "s": seen += {.Successor}
		case: return {0, "DECODE", "invalid ITF vars"}
		}
	}
	if !(.Input in seen && .World in seen && (.Successor in seen) == with_successor) {
		return {0, "DECODE", "invalid ITF vars"}
	}
	states, has_states := root["states"].(json.Array)
	if !has_states || len(states) == 0 {return {0, "DECODE", "missing states"}}
	world := start_custody()
	for value, index in states {
		row, is_row := value.(json.Object)
		meta, has_meta := row["#meta"].(json.Object)
		row_index, numbered := custody_nat(meta["index"])
		inp, has_input := row["inp"].(json.Object)
		required := 4 if with_successor else 3
		_, has_successor := row["s"]
		if !is_row || !has_meta || !numbered || row_index != u64(index) ||
		   !has_input || len(row) != required || len(inp) != 4 || has_successor != with_successor {
			return {index, "DECODE", "invalid state record or index"}
		}
		op, named := inp["op"].(json.String)
		slot, slotted := custody_nat(inp["slot"])
		ticket, ticketed := custody_nat(inp["ticket"])
		flag, flagged := inp["flag"].(json.Boolean)
		if !named || !slotted || slot >= tc.RUN_CAPACITY || !ticketed || ticket > 4 || !flagged {
			return {index, "DECODE", "invalid custody input"}
		}
		if (index == 0) != (op == "init") || (index == 0 && (slot != 0 || ticket != 0 || flag)) {
			return {index, "DECODE", "invalid custody initialization"}
		}
		if (!with_successor && strings.has_prefix(op, "succ-")) ||
		   !custody_step(&world, op, {int(slot), ticket}, flag) {
			return {index, "DECODE", "invalid custody operation"}
		}
		if field := custody_difference(row, observe_custody(&world), with_successor); field != "" {
			return {index, "STATE_MISMATCH", field}
		}
	}
	return {}
}

replay_custody_file :: proc(path: string) -> Custody_Fault {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {return {0, "READ", "cannot read trace"}}
	defer delete(data)
	return custody_document(data)
}

replay_custody_paths :: proc(paths: []string) -> int {
	for path in paths {
		fault := replay_custody_file(path)
		if fault.kind != "" {
			fmt.eprintf("%q step %d kind %s: %s\n", path, fault.index, fault.kind, fault.detail)
			return 1
		}
	}
	fmt.printf("Replayed %d traces (run custody)\n", len(paths))
	return 0
}
