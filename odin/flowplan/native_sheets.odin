package flowplan

import "base:runtime"
import spec "../connectors/googledocs/spec"

// All text borrows the compiled plan until release. Presence distinguishes
// the literal confirm-clear switch from any text operand.
Sheets_View :: struct {
	version: u8,
	operation: spec.ID,
	account, input_sha256: string,
	options: [spec.Option]string,
	present: bit_set[spec.Option],
}

@(private)
Sheets_Record :: struct {
	operation: spec.ID,
	account, input_sha256: Span,
	options: [spec.Option]Span,
	present: bit_set[spec.Option],
}

sheets_operation :: proc "contextless" (qualified: string) -> spec.ID {
	context = runtime.default_context()
	id := spec.lookup(qualified)
	return id if spec.identity(id).product == .Sheets else .Invalid
}

// The selection borrows view's underlying plan strings and the caller's
// operand buffer. Use a separate buffer per synchronous consumer.
sheets_selection :: proc(view: Sheets_View, operands: ^[len(spec.Option)]spec.Operand) -> (spec.Selection, bool) {
	if operands == nil {return {}, false}
	n := 0
	for value, option in view.options {
		if option not_in view.present {
			if value != "" {return {}, false}
			continue
		}
		operands[n] = {option, value, option == .Confirm_Clear}
		n += 1
	}
	if n != card(view.present) {return {}, false}
	s := spec.Selection{view.version, view.operation, view.account, operands[:n], view.input_sha256}
	return s, spec.sheets_selection_valid(s)
}

sheets_view_valid :: proc(view: Sheets_View) -> bool {
	buffer: [len(spec.Option)]spec.Operand
	_, valid := sheets_selection(view, &buffer)
	return valid
}

@(private)
schema_sheets :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "version", "account", "operands"}, 4, &f) ||
	   !positive(s, f.values[1], spec.VERSION) || !literal_text(s, f.values[2], 64) {return false}
	view := Sheets_View{
		version = spec.VERSION,
		operation = sheets_operation(decoded(s, f.values[0])),
		account = decoded(s, f.values[2]),
	}
	token := f.values[3]
	if s.tape[token].kind != .Object {return reject(s, token, .Wrong_Type)}
	prior: [spec.Option]u32
	hash: u32
	for key := token + 1; key < s.tape[token].next; {
		arg := key + 1
		name := decoded(s, key)
		if name == "inputSha256" {
			if hash != 0 {return reject(s, key, .Duplicate_Key, hash)}
			if !literal_text(s, arg, 64) {return false}
			view.input_sha256 = decoded(s, arg)
			if !spec.sheets_hex(view.input_sha256, 64) {return reject(s, arg, .Invalid_Value)}
			hash = key
		} else {
			option: spec.Option
			for spelling, candidate in spec.SHEETS_NAMES {
				if spelling != "" && spelling == name {option = candidate; break}
			}
			if option == .Invalid {return reject(s, key, .Unsupported)}
			if prior[option] != 0 {return reject(s, key, .Duplicate_Key, prior[option])}
			prior[option] = key
			view.present += {option}
			if option == .Confirm_Clear {
				if s.tape[arg].kind != .True {return reject(s, arg, .Wrong_Type)}
			} else {
				if !literal_text(s, arg, spec.SHEETS_MAX_TEXT) {return false}
				view.options[option] = decoded(s, arg)
			}
		}
		key = s.tape[arg].next
	}
	return sheets_view_valid(view) || reject(s, token, .Invalid_Value)
}

@(private)
lower_native_sheets :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	record := Sheets_Record{
		operation = sheets_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	token := lookup_member(s, obj, "operands")
	hash := lookup_member(s, token, "inputSha256")
	if hash != 0 {record.input_sha256 = token_span(s.tape[hash])}
	for name, option in spec.SHEETS_NAMES {
		if name == "" {continue}
		arg := lookup_member(s, token, name)
		if arg == 0 {continue}
		record.present += {option}
		if option != .Confirm_Clear {record.options[option] = token_span(s.tape[arg])}
	}
	return record
}

@(private)
native_sheets_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(Sheets_Record)
	if !ok {return nil}
	view := Sheets_View{
		version = spec.VERSION, operation = record.operation,
		account = material(b.pool, record.account), input_sha256 = material(b.pool, record.input_sha256),
		present = record.present,
	}
	for span, option in record.options {
		view.options[option] = material(b.pool, span)
	}
	if !sheets_view_valid(view) {return nil}
	return view
}
