package spec

import "core:strings"
import "core:unicode/utf8"

FAMILY :: "google-analytics"
VERSION :: 1
MAX_DOCUMENT :: 65536
MAX_DEPTH :: 8
MAX_ROOTS :: 10
MAX_REPLY :: 8 * 1024 * 1024

ID :: distinct u16
Role :: enum u8 {Invalid, Reader, Writer, Admin}
Effect :: enum u8 {Invalid, Read, Write, Delete}
Phase :: enum u16 {Invalid, Request}
Service :: enum u8 {Invalid, Admin_Alpha, Admin_Beta, Data_Alpha, Data_Beta, Tag_Manager}
Method :: enum u8 {Invalid, GET, POST, PATCH, PUT, DELETE}
Result :: enum u8 {Invalid, Object, Connection, List}
Kind :: enum u8 {Resource, Text, Flag, Texts, Json, Page}
Diagnostic :: enum u8 {Invalid, Ok, Unsupported, Missing, Surplus, Value}

File_Ref :: struct {path: string, length: u64, sha256: [32]u8}
Selection :: distinct string
Bounds :: struct {page_size: u16, reply_bytes: u32}
Argument :: struct {name: string, kind: Kind, required: bool}
Row :: struct {
	id: ID,
	name, qualified, field: string,
	role: Role,
	effect: Effect,
	service: Service,
	method: Method,
	route, pattern: string,
	arguments: []Argument,
	result: Result,
	model, collection: string,
	bounds: Bounds,
	syntax, example: string,
	supported: bool,
}

Value :: union {string, bool, Texts, JSON, Page}
Texts :: distinct string // JSON array
JSON :: distinct string
Page :: struct {size: u16, token: string}
Input :: struct {name: string, value: Value}
Arguments :: struct {operation: ID, args: [6]Input, count: u8, select: Selection}
Read :: distinct Arguments
Write :: distinct Arguments
Delete :: distinct Arguments
Operands :: union {Read, Write, Delete}

get :: proc(id: ID) -> Row {
	if id == 0 || int(id) > ROW_COUNT do return {}
	index := int(id) - 1
	if index < len(READER_ROWS) do return READER_ROWS[index]
	index -= len(READER_ROWS)
	if index < len(WRITER_ROWS) do return WRITER_ROWS[index]
	return ADMIN_ROWS[index - len(WRITER_ROWS)]
}

resolve :: proc(name: string) -> ID {
	for i in 1..=ROW_COUNT {
		row := get(ID(i))
		if row.supported && row.name == name do return row.id
	}
	return 0
}

field_row :: proc(field: string) -> Row {
	for i in 1..=ROW_COUNT {
		row := get(ID(i))
		if row.field == field do return row
	}
	return {}
}

host :: proc(service: Service) -> string {
	switch service {
	case .Admin_Alpha, .Admin_Beta: return "analyticsadmin.googleapis.com"
	case .Data_Alpha, .Data_Beta: return "analyticsdata.googleapis.com"
	case .Tag_Manager: return "tagmanager.googleapis.com"
	case .Invalid: return ""
	}
	return ""
}

prefix :: proc(service: Service) -> string {
	switch service {
	case .Admin_Alpha, .Data_Alpha: return "/v1alpha"
	case .Admin_Beta, .Data_Beta: return "/v1beta"
	case .Tag_Manager: return "/tagmanager/v2"
	case .Invalid: return ""
	}
	return ""
}

pack :: proc(id: ID, fields: Arguments) -> Operands {
	args := fields
	args.operation = id
	switch get(id).effect {
	case .Read: return Read(args)
	case .Write: return Write(args)
	case .Delete: return Delete(args)
	case .Invalid: return nil
	}
	return nil
}

unpack :: proc(operands: Operands) -> (Arguments, Effect) {
	switch value in operands {
	case Read: return Arguments(value), .Read
	case Write: return Arguments(value), .Write
	case Delete: return Arguments(value), .Delete
	}
	return {}, .Invalid
}

find :: proc(args: Arguments, name: string) -> Value {
	if int(args.count) > len(args.args) do return nil
	for arg, i in args.args {
		if i == int(args.count) do break
		if arg.name == name do return arg.value
	}
	return nil
}

resource :: proc(args: Arguments, row: Row) -> string {
	for arg in row.arguments {
		if arg.kind == .Resource {
			value, _ := find(args, arg.name).(string)
			return value
		}
	}
	return ""
}

resource_matches :: proc(value, pattern: string) -> bool {
	if len(value) == 0 || len(value) > 1024 || pattern == "" do return false
	value, pattern := value, pattern
	for {
		part, rest, more := split_segment(value)
		expected, tail, expected_more := split_segment(pattern)
		if more != expected_more || part == "" || part == "." || part == ".." || len(part) > 128 do return false
		for c in transmute([]u8)part {
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '~' || c == '-') do return false
		}
		if !strings.has_prefix(expected, "{") && part != expected do return false
		if !more do return true
		value, pattern = rest, tail
	}
}

safe_text :: proc(text: string, limit: int) -> bool {
	if len(text) == 0 || len(text) > limit || !utf8.valid_string(text) do return false
	for c in text {
		if c < 32 || (c >= 127 && c <= 159) do return false
	}
	return true
}

validate :: proc(id: ID, operands: Operands) -> Diagnostic {
	row := get(id)
	if !row.supported do return .Unsupported
	args, effect := unpack(operands)
	if args.operation != id || row.effect != effect || int(args.count) > len(args.args) do return .Invalid
	for arg, i in args.args {
		if i >= int(args.count) {
			if arg.name != "" || arg.value != nil do return .Surplus
			continue
		}
		known := false
		for previous in args.args[:i] {
			if previous.name == arg.name do return .Surplus
		}
		for expected in row.arguments {
			if arg.name != expected.name do continue
			known = true
			#partial switch expected.kind {
			case .Resource:
				value, ok := arg.value.(string)
				if !ok || !resource_matches(value, row.pattern) do return .Value
			case .Text:
				value, ok := arg.value.(string)
				if !ok || !safe_text(value, MAX_DOCUMENT) do return .Value
				if expected.name == "settingSource" && value != "settingSourceUnspecified" && value != "current" && value != "other" do return .Value
			case .Flag:
				if _, ok := arg.value.(bool); !ok do return .Value
			case .Json:
				value, ok := arg.value.(JSON)
				if !ok || len(value) == 0 || len(value) > MAX_DOCUMENT do return .Value
			case .Texts:
				value, ok := arg.value.(Texts)
				if !ok || len(value) == 0 || len(value) > MAX_DOCUMENT do return .Value
			case .Page:
				value, ok := arg.value.(Page)
				if !ok || value.size > row.bounds.page_size || (value.token != "" && !safe_text(value.token, 4096)) do return .Value
			}
		}
		if !known do return .Surplus
	}
	for arg in row.arguments {
		if arg.required && find(args, arg.name) == nil do return .Missing
	}
	if len(args.select) > MAX_DOCUMENT do return .Value
	return .Ok
}

ROW_COUNT :: len(READER_ROWS) + len(WRITER_ROWS) + len(ADMIN_ROWS)

Field :: struct {name, type_name: string}
Model :: struct {name: string, fields: []Field}

report_input :: proc(field: string) -> string {
	for item in REPORT_INPUTS {
		if item.name == field do return item.type_name
	}
	return ""
}

models :: proc() -> [5][]Model {
	return {BASE_MODELS[:], MODEL_DATA_0[:], MODEL_DATA_1[:], MODEL_DATA_2[:], MODEL_DATA_3[:]}
}

model_fields :: proc(name: string) -> []Field {
	if name == "PageInfo" do return PAGE_INFO[:]
	for group in models() {
		for item in group {
			if item.name == name do return item.fields
		}
	}
	return nil
}

@(private)
PAGE_INFO := [?]Field{{"nextPageToken", "String"}}

@(private)
split_segment :: proc(path: string) -> (string, string, bool) {
	i := strings.index_byte(path, '/')
	if i < 0 do return path, "", false
	return path[:i], path[i+1:], true
}
