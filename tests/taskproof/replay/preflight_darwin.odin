package main

import "core:fmt"
import "core:mem"
import "core:strings"
import q "../../../vendor/raven/quint-odin"

Site :: struct {
	model: Model,
	path: string,
	row: int, // -1 for the envelope or input file
}

invalid :: proc(site: Site, field, reason: string) -> bool {
	fmt.eprintfln("taskproof %s path=%q expected_seed=%d row=%d field=%s: %s",
		model_name(site.model), site.path, PRODUCER_SEED, site.row, field, reason)
	return false
}

Kind :: enum { Text, Boolean, Signed, Natural, Unsigned, Record, Text_List, Record_List }

Field :: struct {
	name: string,
	kind: Kind,
	children: []Field,
}

member :: proc(record: q.Json_Object, name: string) -> q.Json_Value {
	for field in record {
		if field.key == name do return field.value
	}
	return nil
}

wrapped_integer :: proc(value: q.Json_Value) -> (q.Big_Int, bool) {
	record, ok := value.(q.Json_Object)
	if !ok || len(record) != 1 || record[0].key != "#bigint" do return "", false
	text, is_text := record[0].value.(string)
	if !is_text do return "", false
	return q.big_int_make(text)
}

record_fields :: proc(site: Site, value: q.Json_Value, fields: []Field, path: string) -> bool {
	record, ok := value.(q.Json_Object)
	if !ok do return invalid(site, path, "expected a record")
	for field in fields {
		child := member(record, field.name)
		if child == nil do return invalid(site, fmt.tprintf("%s.%s", path, field.name), "missing field")
		if !field_valid(site, child, field, fmt.tprintf("%s.%s", path, field.name)) do return false
	}
	if len(record) != len(fields) do return invalid(site, path, "unexpected record field")
	return true
}

field_valid :: proc(site: Site, value: q.Json_Value, field: Field, path: string) -> bool {
	switch field.kind {
	case .Text:
		if _, ok := value.(string); ok do return true
	case .Boolean:
		if _, ok := value.(bool); ok do return true
	case .Signed, .Natural, .Unsigned:
		if number, ok := wrapped_integer(value); ok {
			if field.kind == .Signed {
				if _, fits := q.to_i64(number); fits do return true
			} else {
				if n, fits := q.to_u64(number); fits && (field.kind == .Unsigned || n <= u64(max(i64))) do return true
			}
		}
	case .Record:
		return record_fields(site, value, field.children, path)
	case .Text_List, .Record_List:
		if items, ok := value.(q.Json_Array); ok {
			for item, index in items {
				child_path := fmt.tprintf("%s[%d]", path, index)
				if field.kind == .Record_List {
					if !record_fields(site, item, field.children, child_path) do return false
				} else if _, is_text := item.(string); !is_text {
					return invalid(site, child_path, "expected text")
				}
			}
			return true
		}
	}
	return invalid(site, path, fmt.tprintf("invalid %v value or integer width", field.kind))
}

native_int :: proc(value: q.Json_Value) -> (i64, bool) {
	number, ok := value.(q.Json_Int)
	if !ok do return 0, false
	return q.to_i64(q.Big_Int(number))
}

preflight :: proc(model: Model, path: string, data: []byte, expected_rows: int) -> (int, bool) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a
	site := Site{model, path, -1}
	root, err := q.json_parse(data, a)
	if err != nil do return 0, invalid(site, "JSON", q.error_string(err))
	doc, is_record := root.(q.Json_Object)
	if !is_record || len(doc) != 3 {
		return 0, invalid(site, "ITF", "expected #meta, vars and states in a finite trace")
	}
	if !metadata_valid(site, member(doc, "#meta")) do return 0, false

	fields := model_fields(model)
	vars, vars_ok := member(doc, "vars").(q.Json_Array)
	if !vars_ok || len(vars) != len(fields) do return 0, invalid(site, "vars", "wrong model variable inventory")
	// Quint emits the variables in model schema order.
	for field, i in fields {
		if name, typed := vars[i].(string); !typed || name != field.name {
			return 0, invalid(site, fmt.tprintf("vars[%d]", i), field.name)
		}
	}
	rows, rows_ok := member(doc, "states").(q.Json_Array)
	if !rows_ok || len(rows) == 0 || len(rows) > MAX_ROWS {
		return 0, invalid(site, "states", "expected 1 to 61 rows")
	}
	if expected_rows != 0 && len(rows) != expected_rows {
		return 0, invalid(site, "states", fmt.tprintf("expected %d rows, got %d", expected_rows, len(rows)))
	}
	for raw, index in rows {
		site.row = index
		if !row_valid(site, raw, fields) do return 0, false
	}
	return len(rows), true
}

metadata_valid :: proc(site: Site, value: q.Json_Value) -> bool {
	meta, ok := value.(q.Json_Object)
	if !ok do return invalid(site, "#meta", "missing trace metadata")
	source := fmt.tprintf("tests/taskproof/%s.qnt", model_name(site.model))
	for field in ([?][2]string{{"format", "ITF"},
		{"format-description", "https://apalache-mc.org/docs/adr/015adr-trace.html"},
		{"source", source}, {"status", "ok"}}) {
		if actual, typed := member(meta, field[0]).(string); !typed || actual != field[1] {
			return invalid(site, fmt.tprintf("#meta.%s", field[0]), fmt.tprintf("expected %q", field[1]))
		}
	}
	description, has_description := member(meta, "description").(string)
	if !has_description || !strings.has_prefix(description, "Created by Quint on ") {
		return invalid(site, "#meta.description", "expected Quint producer description")
	}
	if timestamp, typed := native_int(member(meta, "timestamp")); !typed || timestamp <= 0 {
		return invalid(site, "#meta.timestamp", "expected positive integer timestamp")
	}
	// The reviewed Rust producer omits seed from real ITFs. The coordinator
	// must authenticate those files against the seed-12345 producer manifest.
	// If a seed is attached, a contradictory value is an input error.
	seed := member(meta, "seed")
	count := 6
	if seed != nil {
		count += 1
		n, typed := native_int(seed)
		if !typed {
			b, canonical := wrapped_integer(seed)
			if text, is_text := seed.(string); is_text {
				b, canonical = q.big_int_make(text)
			}
			if canonical {n, typed = q.to_i64(b)}
		}
		if !typed || n != PRODUCER_SEED do return invalid(site, "#meta.seed", "expected seed 12345")
	}
	if len(meta) != count do return invalid(site, "#meta", "unexpected producer metadata field")
	return true
}

row_valid :: proc(site: Site, value: q.Json_Value, fields: []Field) -> bool {
	row, ok := value.(q.Json_Object)
	if !ok || len(row) != len(fields) + 1 do return invalid(site, "row", "wrong row field inventory")
	meta, has_meta := member(row, "#meta").(q.Json_Object)
	if !has_meta || len(meta) != 1 do return invalid(site, "#meta.index", "expected index metadata")
	if n, typed := native_int(member(meta, "index")); !typed || n != i64(site.row) {
		return invalid(site, "#meta.index", "expected consecutive zero-based integer index")
	}
	for field in fields {
		if !field_valid(site, member(row, field.name), field, field.name) do return false
	}
	input := member(row, "input").(q.Json_Object)
	op := member(input, "op").(string)
	if (op == "init") != (site.row == 0) do return invalid(site, "input.op", "init is required at row zero only")
	return input_valid(site, op, input)
}
