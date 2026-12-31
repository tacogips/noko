package flowplan

import "base:runtime"
import office "../connectors/googledocs/spec"

@(private)
DRIVE_OPERAND_LIMIT :: 8

// Operand strings borrow the plan through the synchronous selection consumer.
Drive_View :: struct {
	version: u8,
	operation: office.ID,
	account, input_sha256: string,
	count: u8,
	operands: [DRIVE_OPERAND_LIMIT]office.Operand,
}

@(private)
Drive_Record :: struct {
	operation: office.ID,
	account, input_sha256: Span,
	count: u8,
	options: [DRIVE_OPERAND_LIMIT]office.Option,
	values: [DRIVE_OPERAND_LIMIT]Span,
}

drive_operation :: proc "contextless" (qualified: string) -> office.ID {
	context = runtime.default_context()
	id := office.lookup(qualified)
	if office.identity(id).product != .Drive {return .Invalid}
	return id
}

// The slice borrows the caller-owned view while the strings borrow its plan.
drive_selection :: proc(view: ^Drive_View) -> office.Selection {
	if view == nil || int(view.count) > len(view.operands) {return {}}
	return {view.version, view.operation, view.account, view.operands[:view.count], view.input_sha256}
}

drive_view_valid :: proc(view: Drive_View) -> bool {
	checked := view
	if int(checked.count) > len(checked.operands) {return false}
	for arg in checked.operands[checked.count:] {
		if arg != {} {return false}
	}
	return office.drive_selection_valid(drive_selection(&checked))
}

@(private)
schema_drive :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "version", "account", "operands"}, 4, &f) ||
	   !positive(s, f.values[1], office.VERSION) || !literal_text(s, f.values[2], 64) {return false}
	account := decoded(s, f.values[2])
	if !office.drive_account(account) {return reject(s, f.values[2], .Invalid_Value)}
	id := drive_operation(decoded(s, f.values[0]))
	if id == .Invalid {return reject(s, f.values[0], .Unsupported)}
	token := f.values[3]
	if s.tape[token].kind != .Object {return reject(s, token, .Wrong_Type)}
	view := Drive_View{version = office.VERSION, operation = id, account = account}
	prior: [office.Option]u32
	digest_key: u32
	for k := token + 1; k < s.tape[token].next; {
		key, value := decoded(s, k), k + 1
		if key == "inputSha256" {
			if digest_key != 0 {return reject(s, k, .Duplicate_Key, digest_key)}
			digest_key = k
			if !literal_text(s, value, 64) {return false}
			view.input_sha256 = decoded(s, value)
			if !office.drive_sha256(view.input_sha256) {return reject(s, value, .Invalid_Value)}
		} else {
			option := office.drive_option(key)
			if option == .Invalid {return reject(s, k, .Unsupported)}
			if prior[option] != 0 {return reject(s, k, .Duplicate_Key, prior[option])}
			prior[option] = k
			if int(view.count) == len(view.operands) {return reject(s, k, .Count_Limit)}
			arg := &view.operands[view.count]
			arg.option, arg.flag = option, office.drive_flag(option)
			if arg.flag {
				if s.tape[value].kind != .True {return reject(s, value, .Invalid_Value)}
			} else {
				if !literal_text(s, value, office.drive_value_limit(option)) {return false}
				arg.value = decoded(s, value)
			}
			view.count += 1
		}
		k = s.tape[value].next
	}
	return drive_view_valid(view) || reject(s, token, .Invalid_Value)
}

@(private)
lower_native_drive :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	token := lookup_member(s, obj, "operands")
	record := Drive_Record{
		operation = drive_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	if digest := lookup_member(s, token, "inputSha256"); digest != 0 {
		record.input_sha256 = token_span(s.tape[digest])
	}
	// Canonical option order is independent of the member order in source.
	for option in office.Option {
		name := office.drive_option_name(option)
		if name == "" {continue}
		value := lookup_member(s, token, name)
		if value == 0 {continue}
		record.options[record.count] = option
		if !office.drive_flag(option) {record.values[record.count] = token_span(s.tape[value])}
		record.count += 1
	}
	return record
}

@(private)
native_drive_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(Drive_Record)
	if !ok || int(record.count) > len(record.options) {return nil}
	view := Drive_View{
		version = office.VERSION, operation = record.operation, account = material(b.pool, record.account),
		input_sha256 = material(b.pool, record.input_sha256), count = record.count,
	}
	for option, i in record.options[:record.count] {
		view.operands[i] = {option, material(b.pool, record.values[i]), office.drive_flag(option)}
	}
	if !drive_view_valid(view) {return nil}
	return view
}
