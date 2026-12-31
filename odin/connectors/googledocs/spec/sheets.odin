package office_spec

import "core:strings"
import "core:unicode/utf8"

SHEETS_HOST :: "sheets.googleapis.com"
SHEETS_MAX_PATH :: 1023
SHEETS_MAX_TEXT :: 4096

Sheets_Row :: struct {
	id: ID,
	required, optional, one_of: bit_set[Option],
}

@(private, rodata)
SHEETS_ROWS := #partial [ID]Sheets_Row{
	.Spreadsheet_Get = {.Spreadsheet_Get, {.Spreadsheet_Id}, {}, {}},
	.Spreadsheet_Filter = {.Spreadsheet_Filter, {.Spreadsheet_Id, .Input_File}, {}, {}},
	.Values_Get = {.Values_Get, {.Spreadsheet_Id, .Range}, {}, {}},
	.Values_Batch_Get = {.Values_Batch_Get, {.Spreadsheet_Id, .Range}, {}, {}},
	.Values_Filter = {.Values_Filter, {.Spreadsheet_Id, .Input_File}, {}, {}},
	.Metadata_Get = {.Metadata_Get, {.Spreadsheet_Id, .Metadata_Id}, {}, {}},
	.Metadata_Search = {.Metadata_Search, {.Spreadsheet_Id, .Input_File}, {}, {}},
	.Spreadsheet_Create = {.Spreadsheet_Create, {.Title}, {}, {}},
	.Spreadsheet_Update = {.Spreadsheet_Update, {.Spreadsheet_Id, .Confirm_Spreadsheet, .Input_File}, {}, {}},
	.Sheet_Copy = {.Sheet_Copy, {.Spreadsheet_Id, .Sheet_Id, .Destination}, {}, {}},
	.Values_Append = {.Values_Append, {.Spreadsheet_Id, .Range, .Value_Input}, {.Major_Dimension}, {.Input_File, .Json_Values, .Values}},
	.Values_Update = {.Values_Update, {.Spreadsheet_Id, .Range, .Value_Input}, {.Major_Dimension}, {.Input_File, .Json_Values, .Values}},
	.Values_Clear = {.Values_Clear, {.Spreadsheet_Id, .Range, .Confirm_Range}, {}, {}},
	.Values_Batch_Update = {.Values_Batch_Update, {.Spreadsheet_Id, .Input_File}, {.Value_Input}, {}},
	.Values_Batch_Clear = {.Values_Batch_Clear, {.Spreadsheet_Id, .Input_File, .Confirm_Clear}, {}, {}},
	.Values_Filter_Clear = {.Values_Filter_Clear, {.Spreadsheet_Id, .Input_File, .Confirm_Clear}, {}, {}},
	.Values_Filter_Update = {.Values_Filter_Update, {.Spreadsheet_Id, .Input_File}, {.Value_Input}, {}},
}

@(rodata)
SHEETS_NAMES := #partial [Option]string{
	.Spreadsheet_Id = "spreadsheet-id",
	.Metadata_Id = "metadata-id",
	.Range = "range",
	.Input_File = "input-file",
	.Value_Input = "value-input-option",
	.Title = "title",
	.Destination = "destination-spreadsheet-id",
	.Json_Values = "json-values",
	.Values = "values",
	.Major_Dimension = "major-dimension",
	.Sheet_Id = "sheet-id",
	.Confirm_Spreadsheet = "confirm-spreadsheet-id",
	.Confirm_Range = "confirm-range",
	.Confirm_Clear = "confirm-clear",
}

sheets_row :: proc(id: ID) -> Sheets_Row {
	if identity(id).product != .Sheets {return {}}
	return SHEETS_ROWS[id]
}

sheets_resolve :: proc(suffix: string) -> ID {
	if suffix == "" {return .Invalid}
	for row in SHEETS_ROWS {
		if row.id != .Invalid && identity(row.id).suffix == suffix {return row.id}
	}
	return .Invalid
}

sheets_account :: proc(account: string) -> bool {
	return sheets_identifier(account, 64, true)
}

@(private)
sheets_identifier :: proc(s: string, limit: int, account: bool) -> bool {
	if len(s) == 0 || len(s) > limit {return false}
	for i in 0..<len(s) {
		c := s[i]
		if c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {continue}
		if !account && c >= 'A' && c <= 'Z' {continue}
		if (!account || i > 0) && (c == '_' || c == '-') {continue}
		return false
	}
	return true
}

sheets_hex :: proc(s: string, size: int) -> bool {
	if len(s) != size {return false}
	for i in 0..<len(s) {
		c := s[i]
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {return false}
	}
	return true
}

sheets_path :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > SHEETS_MAX_PATH || s[0] != '/' || !sheets_text(s) {return false}
	path := s[1:]
	for {
		part, delim, rest := strings.partition(path, "/")
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {return false}
		if delim == "" {return true}
		path = rest
	}
}

@(private)
sheets_text :: proc(value: string) -> bool {
	return value != "" && len(value) <= SHEETS_MAX_TEXT && utf8.valid_string(value) && strings.index_byte(value, 0) < 0
}

sheets_input_allowed :: proc(row: Sheets_Row, path: string) -> bool {
	if row.id == .Invalid {return false}
	if path == "" {return .Input_File not_in row.required}
	return .Input_File in (row.required + row.optional + row.one_of) && sheets_path(path)
}

// Checks both compiler projections and callers constructing a selection by
// hand. The shared office builder validates full document shape and bytes.
sheets_selection_valid :: proc(s: Selection) -> bool {
	row := sheets_row(s.operation)
	if s.version != VERSION || row.id == .Invalid || !sheets_account(s.account) {return false}
	allowed := row.required + row.optional + row.one_of
	seen: bit_set[Option]
	values: [Option]string
	for operand in s.operands {
		o := operand.option
		if o <= .Invalid || o > max(Option) || o not_in allowed || o in seen {return false}
		seen += {o}
		if operand.flag != (o == .Confirm_Clear) {return false}
		value := operand.value
		if operand.flag {
			if value != "" {return false}
			continue
		}
		if !sheets_text(value) {return false}
		values[o] = value
		#partial switch o {
		case .Spreadsheet_Id, .Metadata_Id, .Destination, .Sheet_Id, .Confirm_Spreadsheet:
			if !sheets_identifier(value, 1024, false) {return false}
		case .Range, .Confirm_Range:
			if s.operation != .Values_Batch_Get && (value == "." || value == "..") {return false}
		case .Value_Input:
			if value != "RAW" && value != "USER_ENTERED" {return false}
		case .Major_Dimension:
			if value != "ROWS" && value != "COLUMNS" {return false}
		}
	}
	if row.required - seen != {} || row.one_of != {} && card(row.one_of & seen) != 1 ||
	   !sheets_input_allowed(row, values[.Input_File]) {return false}
	if .Input_File in seen {
		if !sheets_hex(s.input_sha256, 64) {return false}
	} else if s.input_sha256 != "" {return false}
	if .Confirm_Range in seen && values[.Confirm_Range] != values[.Range] ||
	   .Confirm_Spreadsheet in seen && values[.Confirm_Spreadsheet] != values[.Spreadsheet_Id] {return false}
	if .Values in seen || .Major_Dimension in seen && .Input_File not_in seen {
		return strings.has_prefix(strings.trim_space(values[.Values] if .Values in seen else values[.Json_Values]), "[")
	}
	return true
}
