package documentocr_spec

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import gcs "../../gcsreader/spec"

Mode :: enum u8 {Invalid, Read, Plan, Apply, Status, Help, Discovery}

Selection :: struct {
	id: ID,
	version: Version,
	mode: Mode,
	account, project, location, processor, processor_version, operation_id: string,
	page_token, body, file, mime, documents: string,
	page_size, page_limit: int,
	all_pages: bool,
	intent, confirmation: string,
	gcs_input, gcs_output, storage_account, reader_account: string,
	generation: u64,
}

@(private)
Field :: enum {
	Version, Account, Grant, Project, Location, Processor, Processor_Version, Operation,
	Page_Token, Page_Size, Page_Limit, All_Pages, Body, File, MIME, Input_Read, Paid,
	Documents, Plan, Apply, Confirm, Status, GCS_Input, GCS_Output, Generation,
	Storage_Account, Storage_Grant, Reader_Account, Reader_Grant,
}

@(private)
names := [Field]string {
	.Version = "--version", .Account = "--account", .Grant = "--grant",
	.Project = "--project", .Location = "--location", .Processor = "--processor",
	.Processor_Version = "--processor-version", .Operation = "--operation-id",
	.Page_Token = "--page-token", .Page_Size = "--page-size", .Page_Limit = "--page-limit",
	.All_Pages = "--all-pages", .Body = "--body", .File = "--file", .MIME = "--mime-type",
	.Input_Read = "--allow-input-read", .Paid = "--allow-paid", .Documents = "--documents",
	.Plan = "--plan", .Apply = "--apply", .Confirm = "--confirm", .Status = "--status",
	.GCS_Input = "--gcs-input", .GCS_Output = "--gcs-output", .Generation = "--input-generation",
	.Storage_Account = "--storage-account", .Storage_Grant = "--storage-grant",
	.Reader_Account = "--ocr-reader", .Reader_Grant = "--reader-grant",
}

account_valid :: proc "contextless" (s: string) -> bool {
	if s == "" || len(s) > 64 {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		     c >= '0' && c <= '9' || c == '-' || c == '_') {return false}
	}
	return true
}

decimal :: proc(s: string) -> (u64, bool) {
	if s == "" || len(s) > 20 || (len(s) > 1 && s[0] == '0') {return 0, false}
	for c in transmute([]u8)s {if c < '0' || c > '9' {return 0, false}}
	return strconv.parse_u64(s, 10)
}

hex_id :: proc "contextless" (s: string, length: int) -> bool {
	if len(s) != length {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {return false}
	}
	return true
}

mime_valid :: proc "contextless" (s: string) -> bool {
	switch s {
	case "application/pdf", "image/jpeg", "image/png", "image/tiff", "image/gif",
	     "image/bmp", "image/webp", "text/html", "application/vnd.openxmlformats-officedocument.wordprocessingml.document":
		return true
	}
	return false
}

cursor_valid :: proc(s: string) -> bool {
	if len(s) > MAX_CURSOR || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {if c < 0x20 || c == 0x7f {return false}}
	return true
}

parse :: proc(args: []string) -> (Selection, bool) {
	s := Selection{version = .V1, page_limit = 1}
	if len(args) == 0 || (len(args) == 1 && args[0] == "--help") {
		s.mode = .Help
		return s, true
	}
	operation := args[0]
	if operation == "discovery" {
		if len(args) == 3 && args[1] == "--version" {s.version = version_parse(args[2])}
		if (len(args) != 1 && len(args) != 3) || (len(args) == 3 && args[1] != "--version") ||
		   s.version == .Invalid {return {}, false}
		s.mode = .Discovery
		return s, true
	}
	if len(args) == 2 && args[1] == "--help" {
		row := resolve(.V1beta3, operation)
		s.id, s.mode = row.id, .Help
		return s, row.id != .Invalid
	}
	fields: bit_set[Field]
	values: [Field]string
	grants: bit_set[gcs.Grant]
	for i := 1; i < len(args); i += 1 {
		field: Field
		found := false
		for name, f in names {
			if args[i] == name {field, found = f, true; break}
		}
		if !found || (field in fields && field != .Storage_Grant) {return {}, false}
		fields += {field}
		if field in (bit_set[Field]{.All_Pages, .Input_Read, .Paid, .Plan}) {continue}
		i += 1
		if i >= len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return {}, false}
		values[field] = args[i]
		if field == .Storage_Grant {
			valid := false
			for name, grant in gcs.NAMES {
				if args[i] == name && grant not_in grants {grants += {grant}; valid = true; break}
			}
			if !valid {return {}, false}
		}
	}
	if .Version in fields {s.version = version_parse(values[.Version])}
	row := resolve(s.version, operation)
	s.id, s.account = row.id, values[.Account]
	if row.id == .Invalid || values[.Grant] != row.operation || !account_valid(s.account) {return {}, false}
	common := bit_set[Field]{.Version, .Account, .Grant}
	if .Status in fields {
		if row.role == .Reader || fields - (common + {.Status}) != {} || !hex_id(values[.Status], 32) {return {}, false}
		s.mode, s.intent = .Status, values[.Status]
		return s, true
	}
	required := common + {.Project, .Location}
	required -= {.Version}
	s.project, s.location = values[.Project], values[.Location]
	if !segment(s.project) || !location_valid(s.location) {return {}, false}
	if s.id != .Processors_List && s.id != .Operation_Get {
		s.processor = values[.Processor]
		if !segment(s.processor) {return {}, false}
		required += {.Processor}
	}
	if s.id == .Version_Process || s.id == .Version_Batch {
		s.processor_version = values[.Processor_Version]
		if !segment(s.processor_version) {return {}, false}
		required += {.Processor_Version}
	}
	optional := bit_set[Field]{.Version}
	switch s.id {
	case .Processors_List, .Documents_List:
		s.mode = .Read
		optional += {.Page_Token, .All_Pages, .Page_Limit, .Page_Size}
		if s.id == .Documents_List {optional += {.Body}}
		s.page_token, s.body = values[.Page_Token], values[.Body]
		s.all_pages = .All_Pages in fields
		if !cursor_valid(s.page_token) || s.all_pages && s.page_token != "" {return {}, false}
		if s.all_pages {s.page_limit = 0}
		if .Page_Limit in fields {
			n, ok := decimal(values[.Page_Limit])
			if !ok || n == 0 || n > MAX_PAGES || !s.all_pages {return {}, false}
			s.page_limit = int(n)
		}
		if .Page_Size in fields {
			n, ok := decimal(values[.Page_Size])
			if !ok || n == 0 || n > 100 {return {}, false}
			s.page_size = int(n)
		}
	case .Operation_Get:
		s.mode, s.operation_id = .Read, values[.Operation]
		if !segment(s.operation_id) {return {}, false}
		required += {.Operation}
	case .Process, .Version_Process:
		required += {.Paid, .File, .MIME, .Input_Read}
		optional += {.Body}
		s.file, s.mime, s.body = values[.File], values[.MIME], values[.Body]
		if !mime_valid(s.mime) {return {}, false}
	case .Batch, .Version_Batch:
		required += {.Paid, .GCS_Input, .GCS_Output, .Generation, .Storage_Account, .Storage_Grant, .Reader_Account, .Reader_Grant}
		s.gcs_input, s.gcs_output = values[.GCS_Input], values[.GCS_Output]
		s.storage_account, s.reader_account = values[.Storage_Account], values[.Reader_Account]
		if grants != gcs.ALL || values[.Reader_Grant] != OPERATION_GET ||
		   !account_valid(s.storage_account) || !account_valid(s.reader_account) ||
		   s.storage_account == s.reader_account || s.storage_account == s.account || s.reader_account == s.account {return {}, false}
		if _, ok := gcs.parse(s.gcs_input, false); !ok {return {}, false}
		if _, ok := gcs.parse(s.gcs_output, true); !ok {return {}, false}
		n, ok := decimal(values[.Generation])
		if !ok || n == 0 {return {}, false}
		s.generation = n
	case .Documents_Delete:
		required += {.Documents, .Version}
		if .Reader_Account in fields || .Reader_Grant in fields {
			required += {.Reader_Account, .Reader_Grant}
			s.reader_account = values[.Reader_Account]
			if !account_valid(s.reader_account) || s.reader_account == s.account ||
			   values[.Reader_Grant] != OPERATION_GET {return {}, false}
		}
		s.documents = values[.Documents]
	case .Invalid:
		return {}, false
	}
	if row.role != .Reader {
		if .Plan in fields {
			s.mode = .Plan
			required += {.Plan}
		} else {
			s.mode, s.intent, s.confirmation = .Apply, values[.Apply], values[.Confirm]
			if !hex_id(s.intent, 32) || !hex_id(s.confirmation, 64) {return {}, false}
			required += {.Apply, .Confirm}
		}
	}
	if required - fields != {} || fields - (required + optional) != {} ||
	   len(s.body) > MAX_JSON || len(s.documents) > MAX_JSON {return {}, false}
	return s, true
}
