package flowplan

import "core:strings"
import spec "../connectors/resend/spec"

RESEND_NATIVE_VERSION :: spec.VERSION

// These strings borrow admitted plan storage. Digests are lowercase SHA-256
// of the exact local files. No credentials or approval are part of the source.
Resend_View :: struct {
	version: u8,
	operation: spec.ID,
	account, target, attachment, before, after: string,
	input, input_sha256, output, headers, headers_sha256, body, body_sha256: string,
	limit: int,
}

resend_operation :: proc(name: string) -> spec.ID {
	prefix :: spec.FAMILY + "."
	if !strings.has_prefix(name, prefix) {return .Invalid}
	return spec.resolve(name[len(prefix):])
}

resend_view_valid :: proc(view: Resend_View) -> bool {
	row := spec.get(view.operation)
	if row.id == .Invalid || view.version != RESEND_NATIVE_VERSION || !spec.alias(view.account) {return false}
	if row.role == .Writer {
		return spec.file_path(view.input) && spec.hex_value(view.input_sha256, 64) &&
			view.attachment == "" && view.before == "" && view.after == "" && view.limit == 0 &&
			view.headers == "" && view.headers_sha256 == "" && view.body == "" && view.body_sha256 == "" &&
			view.output == "" && (spec.identifier(view.target) if row.kind == .Update else view.target == "")
	}
	if view.input != "" || view.input_sha256 != "" {return false}
	if row.kind == .Verify {
		return spec.file_path(view.headers) && spec.file_path(view.body) && view.headers != view.body &&
			spec.hex_value(view.headers_sha256, 64) && spec.hex_value(view.body_sha256, 64) && view.output == "" &&
			view.target == "" && view.attachment == "" && view.limit == 0 && view.before == "" && view.after == ""
	}
	if view.headers != "" || view.headers_sha256 != "" || view.body != "" || view.body_sha256 != "" ||
				row.kind != .Download && view.output != "" {return false}
	if row.kind == .Download {
		return spec.identifier(view.target) && spec.identifier(view.attachment) && spec.file_path(view.output) &&
			view.limit == 0 && view.before == "" && view.after == ""
	}
	selection := spec.Selection{mode = .Execute, role = row.role, id = row.id, grant = row.name,
		account = view.account, target = view.target, attachment = view.attachment,
		limit = view.limit, before = view.before, after = view.after}
	return spec.operation_valid(&selection)
}

@(private)
Resend_Field :: enum u8 {
	Op, Version, Account, Target, Attachment, Before, After, Input, Input_Hash, Output,
	Headers, Headers_Hash, Body, Body_Hash, Limit,
}

@(private, rodata)
RESEND_FIELD_NAMES := [?]string{"op", "version", "account", "id", "attachmentId", "before", "after",
	"input", "inputSha256", "output", "headers", "headersSha256", "body", "bodySha256", "limit"}

@(private)
Resend_Record :: struct {
	operation: spec.ID,
	fields: [Resend_Field]Span,
	limit: int,
}

@(private)
schema_resend :: proc(s: ^Schema, obj: u32) -> bool {
	f: Fields
	if !fields(s, obj, RESEND_FIELD_NAMES[:], 3, &f) {return false}
	if !positive(s, f.values[int(Resend_Field.Version)], RESEND_NATIVE_VERSION) {return false}
	limit := f.values[int(Resend_Field.Limit)]
	if limit != 0 && !positive(s, limit, spec.MAX_LIMIT) {return false}
	data: [Resend_Field]string
	for field in Resend_Field {
		token := f.values[int(field)]
		if token == 0 || field == .Version || field == .Limit {continue}
		cap := 4096 if field == .Before || field == .After else 1023
		if !literal_text(s, token, cap) {return false}
		data[field] = decoded(s, token)
		if data[field] == "" {return reject(s, token, .Invalid_Text)}
	}
	view := resend_fields(resend_operation(data[.Op]), data, resend_limit(s, limit))
	return resend_view_valid(view) || reject(s, obj, .Invalid_Value)
}

@(private)
lower_resend :: proc(s: ^Schema, obj: u32) -> Resend_Record {
	out: Resend_Record
	for name, at in RESEND_FIELD_NAMES {
		field := Resend_Field(at)
		token := lookup_member(s, obj, name)
		if token == 0 {continue}
		#partial switch field {
		case .Op: out.operation = resend_operation(decoded(s, token))
		case .Limit: out.limit = resend_limit(s, token)
		case .Version:
		case: out.fields[field] = token_span(s.tape[token])
		}
	}
	return out
}

@(private)
resend_view :: proc(b: ^Backing, record: Resend_Record) -> Resend_View {
	data: [Resend_Field]string
	for span, field in record.fields {data[field] = material(b.pool, span)}
	return resend_fields(record.operation, data, record.limit)
}

@(private)
resend_fields :: proc(id: spec.ID, data: [Resend_Field]string, limit: int) -> Resend_View {
	return {
		version = RESEND_NATIVE_VERSION, operation = id, account = data[.Account], target = data[.Target],
		attachment = data[.Attachment], before = data[.Before], after = data[.After], input = data[.Input],
		input_sha256 = data[.Input_Hash], output = data[.Output], headers = data[.Headers],
		headers_sha256 = data[.Headers_Hash], body = data[.Body], body_sha256 = data[.Body_Hash], limit = limit,
	}
}

@(private)
resend_limit :: proc(s: ^Schema, token: u32) -> int {
	if token == 0 {return 0}
	n, _ := spec.decimal(string(s.source[s.tape[token].start:s.tape[token].end]), spec.MAX_LIMIT)
	return int(n)
}
