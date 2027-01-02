package office_spec

import "core:strings"
import "core:unicode/utf8"

DOCS_HOST :: "docs.googleapis.com"
DOCS_PATH_LIMIT :: 1023
DOCS_VALUE_LIMIT :: 8 * 1024
DOCS_BODY_LIMIT :: 8 * 1024 * 1024
DOCS_OPERAND_LIMIT :: 3

Docs_Keys :: struct {
	allowed, required, one_of: bit_set[Option; u64],
}

docs_lookup :: proc "contextless" (name: string, qualified: bool) -> ID {
	if name == "" {return .Invalid}
	for row, id in IDENTITIES {
		if row.product != .Docs {continue}
		word := row.qualified if qualified else row.suffix
		if name == word {return id}
	}
	return .Invalid
}

docs_keys :: proc(op: ID) -> Docs_Keys {
	#partial switch op {
	case .Document_Get:
		return {{.Document_Id, .Include_Tabs, .Suggestions}, {.Document_Id}, {}}
	case .Document_Create:
		return {{.Title, .Json, .Json_File}, {}, {.Title, .Json, .Json_File}}
	case .Document_Update:
		return {{.Document_Id, .Text, .Json, .Json_File}, {.Document_Id}, {.Text, .Json, .Json_File}}
	}
	return {}
}

docs_option_name :: proc(option: Option) -> string {
	#partial switch option {
	case .Document_Id: return "document-id"
	case .Include_Tabs: return "include-tabs-content"
	case .Suggestions: return "suggestions-view-mode"
	case .Title: return "title"
	case .Text: return "text"
	case .Json: return "json"
	case .Json_File: return "json-file"
	}
	return ""
}

docs_account_valid :: proc(account: string) -> bool {
	if len(account) < 1 || len(account) > 64 {return false}
	for c, i in transmute([]u8)account {
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if i == 0 || c != '_' && c != '-' {return false}
	}
	return true
}

docs_hex_valid :: proc(text: string, length: int) -> bool {
	if len(text) != length {return false}
	for c in transmute([]u8)text {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {return false}
	}
	return true
}

docs_input_path_valid :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > DOCS_PATH_LIMIT || path[0] != '/' ||
	   !utf8.valid_string(path) || strings.contains(path, "${") {return false}
	for c in path {
		if c < ' ' || c == 127 {return false}
	}
	if path[len(path)-1] == '/' {return false}
	rest := path[1:]
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
	}
	return true
}

docs_value_limit :: proc(option: Option) -> int {
	#partial switch option {
	case .Document_Id: return 1024
	case .Json_File: return DOCS_PATH_LIMIT
	case .Title, .Text, .Json: return DOCS_BODY_LIMIT
	case: return DOCS_VALUE_LIMIT
	}
}

@(private)
docs_operand_valid :: proc(operand: Operand) -> bool {
	value := operand.value
	if operand.flag || value == "" || len(value) > docs_value_limit(operand.option) ||
	   !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 ||
	   strings.contains(value, "${") {return false}
	#partial switch operand.option {
	case .Document_Id:
		for c in transmute([]u8)value {
			switch c {
			case 'A'..='Z', 'a'..='z', '0'..='9', '_', '-':
			case: return false
			}
		}
	case .Include_Tabs: return value == "true" || value == "false"
	case .Suggestions:
		return value == "DEFAULT_FOR_CURRENT_ACCESS" || value == "SUGGESTIONS_INLINE" ||
		       value == "PREVIEW_SUGGESTIONS_ACCEPTED" || value == "PREVIEW_WITHOUT_SUGGESTIONS"
	case .Json_File: return docs_input_path_valid(value)
	}
	return true
}

docs_selection_valid :: proc(selection: Selection) -> bool {
	if selection.version != VERSION || !docs_account_valid(selection.account) ||
	   identity(selection.operation).product != .Docs ||
	   len(selection.operands) < 1 || len(selection.operands) > DOCS_OPERAND_LIMIT {return false}
	keys := docs_keys(selection.operation)
	seen: bit_set[Option; u64]
	sources := 0
	for operand in selection.operands {
		if operand.option <= .Invalid || operand.option > max(Option) ||
		   operand.option not_in keys.allowed || operand.option in seen ||
		   !docs_operand_valid(operand) {return false}
		seen += {operand.option}
		if operand.option in keys.one_of {sources += 1}
	}
	return keys.required - seen == {} && (keys.one_of == {} || sources == 1) &&
	       (docs_hex_valid(selection.input_sha256, 64) if .Json_File in seen else selection.input_sha256 == "")
}

// Returned text borrows the same storage as selection.
docs_value :: proc(selection: Selection, option: Option) -> string {
	for operand in selection.operands {
		if operand.option == option {return operand.value}
	}
	return ""
}
