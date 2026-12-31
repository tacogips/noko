package flowplan

import "core:strings"
import spec "../connectors/googleservice/spec"

Google_Service_View :: struct {
	version: u8,
	operation: spec.ID,
	account: string,
	operands: spec.Operands,
}

@(private)
Google_Service_Record :: struct {
	operation: spec.ID,
	account: Span,
	fields: [spec.Field]Span,
	permissions: [spec.MAX_PERMISSIONS]Span,
	permission_count: int,
	value: i64,
}

@(private)
google_operation :: proc(name: string) -> spec.Descriptor {
	prefix :: spec.FAMILY + "."
	if !strings.has_prefix(name, prefix) {return {}}
	return spec.select(spec.VERSION, name[len(prefix):])
}

@(private)
schema_google_service :: proc(s: ^Schema, obj: u32) -> bool {
	descriptor := google_operation(decoded(s, lookup_member(s, obj, "op")))
	names := [3 + len(spec.Field)]string{0 = "op", 1 = "account", 2 = "version"}
	for field in spec.Field {names[3 + int(field)] = spec.field_name(field)}
	f: Fields
	if !fields(s, obj, names[:], 2, &f) {return false}
	if !literal_text(s, f.values[1], 64) {return false}
	if !spec.account_name(decoded(s, f.values[1])) {return reject(s, f.values[1], .Invalid_Value)}
	if v := f.values[2]; v != 0 {
		if !positive(s, v, spec.VERSION) {return false}
	}
	args: spec.Operands
	for field in spec.Field {
		token := f.values[3 + int(field)]
		if field not_in descriptor.fields {
			if token != 0 {return reject(s, token, .Unsupported)}
			continue
		}
		if !required(s, obj, token, spec.field_name(field)) {return false}
		if field == .Permissions {
			if s.tape[token].kind != .Array {return reject(s, token, .Wrong_Type)}
			for i := token+1; i < s.tape[token].next; i = s.tape[i].next {
				if args.permission_count == spec.MAX_PERMISSIONS {return reject(s, i, .Count_Limit)}
				if !literal_text(s, i, spec.MAX_ID_BYTES) {return false}
				args.permissions[args.permission_count] = decoded(s, i)
				args.permission_count += 1
			}
			args.fields += {.Permissions}
		} else {
			if !literal_text(s, token, spec.MAX_SEGMENT_BYTES) {return false}
			if !spec.set_field(&args, field, decoded(s, token)) {return reject(s, token, .Invalid_Value)}
		}
	}
	return (spec.valid(descriptor.id, &args) && spec.project_operand_valid(descriptor.id, args.project)) ||
		reject(s, obj, .Invalid_Value)
}

@(private)
lower_google_service :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	descriptor := google_operation(decoded(s, lookup_member(s, obj, "op")))
	record := Google_Service_Record{
		operation = descriptor.id,
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	for field in descriptor.fields {
		token := lookup_member(s, obj, spec.field_name(field))
		if field == .Permissions {
			for i := token+1; i < s.tape[token].next; i = s.tape[i].next {
				record.permissions[record.permission_count] = token_span(s.tape[i])
				record.permission_count += 1
			}
		} else if field == .Value {
			input: spec.Operands
			if spec.set_field(&input, field, decoded(s, token)) {record.value = input.value}
		} else {
			record.fields[field] = token_span(s.tape[token])
		}
	}
	return record
}

@(private)
google_service_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	pool := b.pool
	record, known := operands^.(Google_Service_Record)
	if !known {return nil}
	descriptor := spec.get(record.operation)
	args: spec.Operands
	for field in descriptor.fields {
		#partial switch field {
		case .Permissions:
			for span in record.permissions[:record.permission_count] {
				args.permissions[args.permission_count] = material(pool, span)
				args.permission_count += 1
			}
			args.fields += {.Permissions}
		case .Value:
			args.fields += {.Value}
			args.value = record.value
		case:
			if !spec.set_field(&args, field, material(pool, record.fields[field])) {return nil}
		}
	}
	return Google_Service_View{spec.VERSION, record.operation, material(pool, record.account), args}
}
