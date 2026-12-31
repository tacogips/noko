package flowplan

import "core:unicode/utf8"
import spec "../connectors/googleservice/spec"

GMAIL_NATIVE_VERSION :: 1
GMAIL_QUERY_LIMIT :: 4096
GMAIL_FIRST_LIMIT :: 100
GMAIL_FIRST_DEFAULT :: 25

// Strings borrow the compiled plan until release. Drafts carry only a digest.
Gmail_View :: struct {
	version: u8,
	operation: Native_Op,
	account, query: string,
	first: int,
	mail_sha256: string,
}

@(private)
Gmail_Record :: struct {
	operation: Native_Op,
	account, query, mail_sha256: Span,
	first: int,
}

gmail_operation :: proc(op: Native_Op) -> bool {
	return op == .Gmail_Collect || op == .Gmail_Resume || op == .Gmail_Draft_Create
}

gmail_view_valid :: proc(op: Native_Op, view: Gmail_View) -> bool {
	if !gmail_operation(op) || view.operation != op || view.version != GMAIL_NATIVE_VERSION ||
	   !spec.account_name(view.account) {return false}
	if op == .Gmail_Draft_Create {
		return view.query == "" && view.first == 0 && gmail_mail_hash(view.mail_sha256)
	}
	return view.mail_sha256 == "" && view.first >= 1 && view.first <= GMAIL_FIRST_LIMIT && gmail_query(view.query)
}

@(private)
gmail_query :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > GMAIL_QUERY_LIMIT || !utf8.valid_string(text) {return false}
	for c in transmute([]u8)text {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

@(private)
gmail_mail_hash :: proc(text: string) -> bool {
	if len(text) != 64 {return false}
	for c in transmute([]u8)text {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
schema_gmail_account :: proc(s: ^Schema, token: u32) -> bool {
	if !literal_text(s, token, 64) {return false}
	return spec.account_name(decoded(s, token)) || reject(s, token, .Invalid_Value)
}

@(private)
schema_gmail_read :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "account", "q", "first"}, 3, &f) ||
	   !schema_gmail_account(s, f.values[1]) || !literal_text(s, f.values[2], GMAIL_QUERY_LIMIT) {return false}
	if !gmail_query(decoded(s, f.values[2])) {return reject(s, f.values[2], .Invalid_Text)}
	first := f.values[3]
	return first == 0 || positive(s, first, GMAIL_FIRST_LIMIT)
}

@(private)
schema_gmail_draft :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, {"op", "account", "mailSha256"}, 3, &f) ||
	   !schema_gmail_account(s, f.values[1]) || !literal_text(s, f.values[2], 64) {return false}
	return gmail_mail_hash(decoded(s, f.values[2])) || reject(s, f.values[2], .Invalid_Value)
}

@(private)
lower_gmail :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	descriptor, _ := native_descriptor(decoded(s, lookup_member(s, obj, "op")))
	record := Gmail_Record{operation = descriptor.op, account = token_span(s.tape[lookup_member(s, obj, "account")])}
	if record.operation == .Gmail_Draft_Create {
		record.mail_sha256 = token_span(s.tape[lookup_member(s, obj, "mailSha256")])
	} else {
		record.query = token_span(s.tape[lookup_member(s, obj, "q")])
		record.first = GMAIL_FIRST_DEFAULT
		if token := lookup_member(s, obj, "first"); token != 0 {
			record.first = 0
			for digit in s.source[s.tape[token].start:s.tape[token].end] {
				record.first = record.first * 10 + int(digit - '0')
			}
		}
	}
	return record
}

@(private)
native_gmail_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	row, ok := operands^.(Gmail_Record)
	if !ok {return nil}
	return Gmail_View{GMAIL_NATIVE_VERSION, row.operation, material(b.pool, row.account),
		material(b.pool, row.query), row.first, material(b.pool, row.mail_sha256)}
}
