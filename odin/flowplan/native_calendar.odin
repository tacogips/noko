package flowplan

import "core:slice"
import cal "../connectors/calendar/spec"

Calendar_View :: struct {
	version: u8,
	account: string,
	selection: cal.Selection,
}

@(private)
Calendar_Record :: struct {
	operation: cal.ID,
	account: Span,
	args: [cal.Option]Span,
}

calendar_operation :: proc "contextless" (qualified: string) -> cal.ID {
	prefix :: cal.FAMILY + "."
	if len(qualified) <= len(prefix) || qualified[:len(prefix)] != prefix {return .Invalid}
	return cal.resolve(qualified[len(prefix):])
}

calendar_view_valid :: proc(v: Calendar_View) -> bool {
	return v.version == cal.VERSION && cal.account_valid(v.account) && cal.valid(v.selection)
}

@(private)
schema_calendar :: proc(s: ^Schema, obj: u32) -> bool {
	f, operands: Fields
	if !fields(s, obj, {"op", "version", "account", "operands"}, 4, &f) ||
	   !positive(s, f.values[1], cal.VERSION) || !literal_text(s, f.values[2], 64) ||
	   !fields(s, f.values[3], slice.enumerated_array(&cal.NAMES)[1:], 0, &operands) {return false}
	v := Calendar_View{version = cal.VERSION, account = decoded(s, f.values[2])}
	v.selection.id = calendar_operation(decoded(s, f.values[0]))
	for _, key in cal.NAMES {
		if key == .Invalid {continue}
		token := operands.values[int(key) - 1]
		if token == 0 {continue}
		if !literal_text(s, token, cal.MAX_BODY if key == .Body else cal.MAX_URL) {return false}
		v.selection.args[key] = decoded(s, token)
		if v.selection.args[key] == "" {return reject(s, token, .Invalid_Text)}
	}
	return calendar_view_valid(v) || reject(s, obj, .Invalid_Value)
}

@(private)
lower_native_calendar :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	record := Calendar_Record{
		operation = calendar_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	operands := lookup_member(s, obj, "operands")
	for name, i in cal.NAMES {
		if i == .Invalid {continue}
		if token := lookup_member(s, operands, name); token != 0 {
			record.args[i] = token_span(s.tape[token])
		}
	}
	return record
}

@(private)
native_calendar_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	record, ok := operands^.(Calendar_Record)
	if !ok {return nil}
	view := Calendar_View{version = cal.VERSION, account = material(b.pool, record.account)}
	view.selection.id = record.operation
	for span, option in record.args {view.selection.args[option] = material(b.pool, span)}
	if !calendar_view_valid(view) {return nil}
	return view
}
