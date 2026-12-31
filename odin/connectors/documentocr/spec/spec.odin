package documentocr_spec


FAMILY :: "google-document-ocr"
GLOBAL_HOST :: "documentai.googleapis.com"
MAX_JSON :: 16 * 1024 * 1024
MAX_FILE :: 10 * 1024 * 1024
MAX_CURSOR :: 4096
MAX_PAGES :: 10000
MAX_DELETE :: 100

V1_DISCOVERY :: #load("v1.json", string)
V1BETA3_DISCOVERY :: #load("v1beta3.json", string)

Version :: enum u8 {Invalid, V1, V1beta3}
Role :: enum u8 {Invalid, Reader, Writer, Deleter}
ID :: enum u8 {
	Invalid, Processors_List, Documents_List, Operation_Get,
	Process, Version_Process, Batch, Version_Batch, Documents_Delete,
}

Descriptor :: struct {
	id: ID,
	operation: string,
	role: Role,
	only_beta: bool,
	post: bool,
	syntax: string,
}

P :: "projects.locations.processors."
OPERATION_GET :: "projects.locations.operations.get"
BASE :: " --project PROJECT --location LOCATION"
VERSION :: " --processor-version VERSION"
PROCESSOR :: " --processor PROCESSOR"
PLAN :: " (--plan | --apply ID --confirm DIGEST)"
PAID :: " --allow-paid"
BATCH :: " --gcs-input URI --input-generation GENERATION --gcs-output URI --storage-account NAME --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list --ocr-reader NAME --reader-grant " + OPERATION_GET

@(private)
rows := [ID]Descriptor {
	.Invalid = {},
	.Processors_List = {.Processors_List, P + "list", .Reader, false, false, BASE},
	.Documents_List = {.Documents_List, P + "dataset.listDocuments", .Reader, true, true, BASE + PROCESSOR},
	.Operation_Get = {.Operation_Get, OPERATION_GET, .Reader, false, false, BASE + " --operation-id ID"},
	.Process = {.Process, P + "process", .Writer, false, true, BASE + PROCESSOR + " --file PATH --mime-type MIME --allow-input-read" + PAID + PLAN},
	.Version_Process = {.Version_Process, P + "processorVersions.process", .Writer, false, true, BASE + PROCESSOR + VERSION + " --file PATH --mime-type MIME --allow-input-read" + PAID + PLAN},
	.Batch = {.Batch, P + "batchProcess", .Writer, false, true, BASE + PROCESSOR + BATCH + PAID + PLAN},
	.Version_Batch = {.Version_Batch, P + "processorVersions.batchProcess", .Writer, false, true, BASE + PROCESSOR + VERSION + BATCH + PAID + PLAN},
	.Documents_Delete = {.Documents_Delete, P + "dataset.batchDeleteDocuments", .Deleter, true, true, BASE + PROCESSOR + " --documents JSON" + PLAN},
}

COUNT :: len(rows) - 1

at :: proc "contextless" (index: int) -> Descriptor {
	if index < 0 || index >= COUNT {return {}}
	return rows[ID(index+1)]
}

get :: proc "contextless" (id: ID) -> Descriptor {
	if int(id) >= len(rows) {return {}}
	return rows[id]
}

resolve :: proc "contextless" (version: Version, name: string) -> Descriptor {
	suffix := name
	if len(name) >= len("documentai.") && name[:len("documentai.")] == "documentai." {suffix = name[len("documentai."):]} 
	for row in rows {
		if row.id != .Invalid && row.operation == suffix &&
		   (version == .V1beta3 || (version == .V1 && !row.only_beta)) {return row}
	}
	return {}
}

version_text :: proc "contextless" (v: Version) -> string {
	switch v {
	case .V1: return "v1"
	case .V1beta3: return "v1beta3"
	case .Invalid: return ""
	}
	return ""
}

version_parse :: proc "contextless" (s: string) -> Version {
	switch s {
	case "v1": return .V1
	case "v1beta3": return .V1beta3
	}
	return .Invalid
}

discovery :: proc "contextless" (v: Version) -> string {
	switch v {
	case .V1: return V1_DISCOVERY
	case .V1beta3: return V1BETA3_DISCOVERY
	case .Invalid: return ""
	}
	return ""
}

role_text :: proc "contextless" (role: Role) -> string {
	switch role {
	case .Reader: return "reader"
	case .Writer: return "writer"
	case .Deleter: return "deleter"
	case .Invalid: return ""
	}
	return ""
}

segment :: proc "contextless" (s: string) -> bool {
	if s == "" || len(s) > 512 || s == "." || s == ".." {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		     c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {return false}
	}
	return true
}

location_valid :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 48 || s[0] == '-' || s[len(s)-1] == '-' {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return false}
	}
	return true
}

// The result borrows output or is the global host literal.
host_for :: proc "contextless" (location: string, output: []u8) -> (string, bool) {
	if !location_valid(location) {return "", false}
	if location == "global" {return GLOBAL_HOST, true}
	suffix :: "-documentai.googleapis.com"
	if len(location) + len(suffix) > len(output) {return "", false}
	n := copy(output, location)
	n += copy(output[n:], suffix)
	return string(output[:n]), true
}

is_batch :: proc "contextless" (id: ID) -> bool {return id == .Batch || id == .Version_Batch}
is_process :: proc "contextless" (id: ID) -> bool {return id == .Process || id == .Version_Process}
