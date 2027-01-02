// Package eventhistory reads committed historical event receipts and inbound
// reply summaries below one explicit private base directory. It never creates,
// repairs, migrates or deletes anything.
package eventhistory

MAX_LOG_BYTES :: 64 * 1024 * 1024
// Largest write-ahead-format database image copied into memory.
MAX_IMAGE_BYTES :: 256 * 1024 * 1024
// Parsed values in one receipt record.
MAX_RECORD_NODES :: 1 << 21
// Serialized rows retained at once.
MAX_RETAINED_BYTES :: 128 * 1024 * 1024
MAX_DEPTH :: 127

RECEIPTS_DIR :: "events"
RECEIPTS_LEAF :: "receipts.jsonl"
DATABASE_DIR :: "sessions"
DATABASE_LEAF :: "runtime-message-log.sqlite"

Error :: enum u8 {
	None,
	Bad_Root,
	Bad_Limit,
	Missing,
	Unsafe,
	Invalid_Record,
	Too_Large,
	Changed,
	Busy,
	Unsupported_Journal,
	Schema,
	Invalid_Value,
	Corrupt,
	Io,
	Resource,
	Bad_Id,
	Receipt_Not_Found,
	Receipt_Conflict,
}

// One bounded constant per error. Never contains file or database bytes.
error_message :: proc "contextless" (err: Error) -> string {
	switch err {
	case .None: return "no error"
	case .Bad_Root: return "the local root is not an absolute canonical path"
	case .Bad_Limit: return "--limit must be between 1 and 1000"
	case .Missing: return "historical data was not found"
	case .Unsafe: return "historical storage is not private, is linked or is not a regular file"
	case .Invalid_Record: return "the receipt log contains an invalid record"
	case .Too_Large: return "historical data exceeds the read limit"
	case .Changed: return "historical data changed while it was read"
	case .Busy: return "the historical data is locked"
	case .Unsupported_Journal: return "the database journal state cannot be read without writing"
	case .Schema: return "the database schema is missing or unsupported"
	case .Invalid_Value: return "a database row has an invalid value"
	case .Corrupt: return "the database is corrupt"
	case .Io: return "reading historical data failed"
	case .Bad_Id: return "invalid receipt id"
	case .Receipt_Not_Found: return "receipt not found"
	case .Receipt_Conflict: return "conflicting receipt identities"
	case .Resource: return "a resource limit was reached"
	}
	return "reading historical data failed"
}

// Rows in publication order. Each is one compact JSON object with sorted keys.
Snapshot :: struct {
	rows: []string,
}

destroy :: proc(s: ^Snapshot, allocator := context.allocator) {
	for row in s.rows {
		delete(row, allocator)
	}
	delete(s.rows, allocator)
	s^ = {}
}
