package flowplan

import "core:strings"
import "core:mem"
import operands "../connectors/documentocr/operands"
import spec "../connectors/documentocr/spec"

DocumentOCR_View :: struct {
	selection: spec.Selection,
}

DocumentOCR_Field :: enum {
	Op, Account, Version, Project, Location, Processor, Processor_Version, Operation,
	Page_Token, Page_Size, Page_Limit, All_Pages, Body, File, MIME, Input_Read, Paid,
	Documents, GCS_Input, GCS_Output, Generation, Storage_Account, Reader_Account,
}

@(private)
documentocr_fields := [DocumentOCR_Field]string {
	.Op = "op", .Account = "account", .Version = "version", .Project = "project",
	.Location = "location", .Processor = "processor", .Processor_Version = "processorVersion",
	.Operation = "operationId", .Page_Token = "pageToken", .Page_Size = "pageSize",
	.Page_Limit = "pageLimit", .All_Pages = "allPages", .Body = "body", .File = "file",
	.MIME = "mimeType", .Input_Read = "allowInputRead", .Paid = "allowPaid", .Documents = "documents",
	.GCS_Input = "gcsInput", .GCS_Output = "gcsOutput", .Generation = "inputGeneration",
	.Storage_Account = "storageAccount", .Reader_Account = "readerAccount",
}

@(private)
documentocr_options := [DocumentOCR_Field]string {
	.Op = "", .Account = "--account", .Version = "--version", .Project = "--project",
	.Location = "--location", .Processor = "--processor", .Processor_Version = "--processor-version",
	.Operation = "--operation-id", .Page_Token = "--page-token", .Page_Size = "--page-size",
	.Page_Limit = "--page-limit", .All_Pages = "--all-pages", .Body = "--body", .File = "--file",
	.MIME = "--mime-type", .Input_Read = "--allow-input-read", .Paid = "--allow-paid", .Documents = "--documents",
	.GCS_Input = "--gcs-input", .GCS_Output = "--gcs-output", .Generation = "--input-generation",
	.Storage_Account = "--storage-account", .Reader_Account = "--ocr-reader",
}

@(private)
DocumentOCR_Record :: struct {
	fields: [DocumentOCR_Field]Span,
	flags: bit_set[DocumentOCR_Field],
}

documentocr_operation :: proc(name: string, version: spec.Version) -> spec.Descriptor {
	prefix :: spec.FAMILY + "."
	if !strings.has_prefix(name, prefix) {return {}}
	operation := name[len(prefix):]
	row := spec.resolve(version, operation)
	if row.operation != operation {return {}}
	return row
}

@(private)
documentocr_flag :: proc(field: DocumentOCR_Field) -> bool {
	return field == .All_Pages || field == .Input_Read || field == .Paid
}

@(private)
documentocr_select :: proc(values: ^[DocumentOCR_Field]string, flags: bit_set[DocumentOCR_Field]) -> (DocumentOCR_View, bool) {
	version := spec.version_parse(values[.Version])
	row := documentocr_operation(values[.Op], version)
	if row.id == .Invalid || values[.Account] == "" {return {}, false}
	args: [2*len(DocumentOCR_Field)+12]string
	i := copy(args[:], []string{row.operation, "--grant", row.operation})
	for option, field in documentocr_options {
		if field == .Op {continue}
		if documentocr_flag(field) {
			if field in flags {i += copy(args[i:], []string{option})}
		} else if values[field] != "" {
			i += copy(args[i:], []string{option, values[field]})
		}
	}
	if row.role != .Reader {i += copy(args[i:], []string{"--plan"})}
	if values[.Reader_Account] != "" {
		i += copy(args[i:], []string{"--reader-grant", spec.OPERATION_GET})
	}
	if spec.is_batch(row.id) {
		i += copy(args[i:], []string{"--storage-grant", "buckets.get", "--storage-grant", "objects.get", "--storage-grant", "objects.list"})
	}
	s, ok := spec.parse(args[:i])
	if !ok {return {}, false}
	if spec.is_process(s.id) {
		if len(s.file) < 2 || s.file[0] != '/' || !clean_components(s.file[1:]) {return {}, false}
		components := s.file[1:]
		for part in strings.split_iterator(&components, "/") {
			if len(part) > 255 {return {}, false}
		}
	}
	return {s}, ok
}

// The integration descriptor uses these functions to lower closed literal
// operands. File and Storage inputs remain named references in plan storage.
@(private)
schema_documentocr :: proc(s: ^Schema, obj: u32) -> bool {
	names: [len(DocumentOCR_Field)]string
	for field in DocumentOCR_Field {names[int(field)] = documentocr_fields[field]}
	f: Fields
	if !fields(s, obj, names[:], 3, &f) {return false}
	values: [DocumentOCR_Field]string
	flags: bit_set[DocumentOCR_Field]
	for field in DocumentOCR_Field {
		token := f.values[int(field)]
		if token == 0 {continue}
		if documentocr_flag(field) {
			if s.tape[token].kind != .True {return reject(s, token, .Invalid_Value)}
			flags += {field}
		} else {
			limit := 4096 if field != .Body && field != .Documents else spec.MAX_JSON
			if !literal_text(s, token, limit) {return false}
			values[field] = decoded(s, token)
			if values[field] == "" {return reject(s, token, .Invalid_Value)}
		}
	}
	view, valid := documentocr_select(&values, flags)
	if !valid {return reject(s, obj, .Invalid_Value)}
	sel := view.selection
	if sel.body == "" && sel.documents == "" {return true}
	scratch: operands.Scratch
	if !operands.scratch_open(&scratch, 64*mem.Megabyte) {return reject(s, obj, .Invalid_Value)}
	defer operands.scratch_close(&scratch)
	a := operands.scratch_allocator(&scratch)
	token := f.values[int(DocumentOCR_Field.Body)]
	#partial switch sel.id {
	case .Documents_Delete:
		token = f.values[int(DocumentOCR_Field.Documents)]
		_, _, valid = operands.delete_body(sel.documents, spec.MAX_DELETE, a)
	case .Documents_List:
		_, valid = operands.parameters(sel, 100, a)
	case .Process, .Version_Process:
		_, valid = operands.process_options(sel.body, a)
	case:
		return reject(s, obj, .Invalid_Value)
	}
	return valid || reject(s, token, .Invalid_Value)
}

@(private)
lower_documentocr_record :: proc(s: ^Schema, obj: u32) -> DocumentOCR_Record {
	r: DocumentOCR_Record
	for name, field in documentocr_fields {
		token := lookup_member(s, obj, name)
		if token == 0 {continue}
		if documentocr_flag(field) {r.flags += {field}}
		else {r.fields[field] = token_span(s.tape[token])}
	}
	return r
}

@(private)
documentocr_view_record :: proc(b: ^Backing, r: DocumentOCR_Record) -> (DocumentOCR_View, bool) {
	values: [DocumentOCR_Field]string
	for span, field in r.fields {values[field] = material(b.pool, span)}
	return documentocr_select(&values, r.flags)
}
