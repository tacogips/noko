package flowplan

import "core:mem"
import "core:slice"
import ga "../connectors/gmail/spec"

// Strings borrow the admitted plan. No runtime right is stored in this view.
Gmail_Action_View :: struct {
	version: u8,
	operation: ga.ID,
	account: string,
	selection: ga.Selection,
}

@(private)
Gmail_Action_Record :: struct {
	operation: ga.ID,
	account: Span,
	fields: [ga.Option]Span,
	label_array: Span,
	first: int,
	booleans: ga.Options,
	truth: ga.Options,
}

gmail_action_operation :: ga.qualified

gmail_action_view_valid :: proc(v: Gmail_Action_View) -> bool {
	if v.version != ga.VERSION || !ga.account_name(v.account) {return false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	return ga.selection_valid(v.operation, v.selection, mem.dynamic_arena_allocator(&arena))
}

@(private, rodata)
GMAIL_ACTION_FIELDS := [4]string{"op", "version", "account", "operands"}

@(private)
gmail_action_boolean :: proc(opt: ga.Option) -> bool {
	return opt == .As_Attachment || opt == .Deleted || opt == .Never_Mark_Spam || opt == .Process_For_Calendar
}

@(private)
gmail_action_number :: proc(s: ^Schema, token: u32) -> int {
	n := 0
	for digit in s.source[s.tape[token].start:s.tape[token].end] {
		n = n * 10 + int(digit - '0')
	}
	return n
}

@(private)
schema_gmail_action :: proc(s: ^Schema, obj: u32) -> bool {
	top, operands: Fields
	if !fields(s, obj, GMAIL_ACTION_FIELDS[:], 4, &top) ||
	   !positive(s, top.values[1], ga.VERSION) ||
	   !schema_gmail_account(s, top.values[2]) ||
	   !fields(s, top.values[3], slice.enumerated_array(&ga.NAMES), 0, &operands) {return false}
	view := Gmail_Action_View{version = ga.VERSION, operation = gmail_action_operation(decoded(s, top.values[0])),
		account = decoded(s, top.values[2])}
	for opt in ga.Option {
		token := operands.values[int(opt)]
		if token == 0 {continue}
		t := s.tape[token]
		switch {
		case opt == .First:
			if !positive(s, token, GMAIL_FIRST_LIMIT) {return false}
			view.selection.first = gmail_action_number(s, token)
		case opt == .Label_Ids:
			if t.kind != .Array {return reject(s, token, .Wrong_Type)}
			view.selection.values[opt] = string(s.source[t.start:t.end])
		case gmail_action_boolean(opt):
			if t.kind != .True && t.kind != .False {return reject(s, token, .Wrong_Type)}
			view.selection.values[opt] = "true" if t.kind == .True else "false"
		case:
			cap := ga.LIMITS[opt]
			if opt == .Id && view.operation == .Attachment_Get {cap = 2048}
			if !literal_text(s, token, cap) {return false}
			value := decoded(s, token)
			if value == "" {return reject(s, token, .Invalid_Text)}
			view.selection.values[opt] = value
		}
	}
	return gmail_action_view_valid(view) || reject(s, obj, .Invalid_Value)
}

@(private)
lower_native_gmail_action :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	record := Gmail_Action_Record{
		operation = gmail_action_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	operands := lookup_member(s, obj, "operands")
	for name, opt in ga.NAMES {
		token := lookup_member(s, operands, name)
		if token == 0 {continue}
		t := s.tape[token]
		switch {
		case opt == .First:
			record.first = gmail_action_number(s, token)
		case opt == .Label_Ids:
			record.label_array = {t.start, t.end - t.start}
		case gmail_action_boolean(opt):
			record.booleans += {opt}
			if t.kind == .True {record.truth += {opt}}
		case:
			record.fields[opt] = token_span(t)
		}
	}
	return record
}

@(private)
native_gmail_action_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	r, ok := operands^.(Gmail_Action_Record)
	if !ok {return nil}
	view := Gmail_Action_View{
		version = ga.VERSION, operation = r.operation, account = material(b.pool, r.account),
		selection = {first = r.first},
	}
	for span, opt in r.fields {view.selection.values[opt] = material(b.pool, span)}
	for opt in ga.Option {
		if opt in r.booleans {view.selection.values[opt] = "true" if opt in r.truth else "false"}
	}
	view.selection.values[.Label_Ids] = material(b.source, r.label_array)
	return view
}
