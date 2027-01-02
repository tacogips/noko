// Package engine is the Hako generation store shared by `noko search-index` and
// the local knowledge search: immutable generations of two Hako SQLite files
// (encoded literal fields and word fields) under one durable head. The caller
// owns the private directory descriptor, every projection row and the literal
// encoder. This package never opens a store, grants access or ranks across
// sources, and imports no workboard or retrieval code. The pure publication and
// visibility decisions live in searchindex/policy.
package searchindex_engine

import "core:mem"
import hako "../../../vendor/hako/search"
import policy "../policy"

// Literal representation of one field of at most max_scalars scalars. The
// result is owned by the caller when non-empty.
Encoder :: #type proc(text: string, max_scalars: int, allocator: mem.Allocator) -> (string, bool)

SCOPE :: "noko-search" // the Hako scope every record uses
FORMAT :: 1
ANALYZER :: "hako-fts5-unicode61-trigram-1"
MAX_DOCS :: 1_000_000
MAX_KEY_BYTES :: 64
MAX_IDENTITY_BYTES :: 4096
MAX_MANIFEST_BYTES :: 256 * 1024 * 1024
MAX_FILE_BYTES :: 4 * 1024 * 1024 * 1024
MAX_GENERATION_PROBES :: 4096 // ids a new stage tries past the head
// Ids below the head that every publication examines for retirement.
SWEEP_RECENT :: 4096
// Older ids one publication examines.
SWEEP_BUDGET :: 4096

Mode :: enum u8 {
	Literal,
	Word,
}

// One eligible projected row. Strings are borrowed for the duration of a call.
// title and body are the prepared, redacted text, never the encoded literal.
Doc :: struct {
	key, title, body: string,
}

// What the caller captured. vector binds the exact source versions, image
// fingerprints, principal and grant epoch. identity binds directory identities
// and bindings so a copied or rebound index is refused.
Target :: struct {
	vector:        policy.Vector,
	identity:      string,
	field_scalars: int, // bound for literal field encoding
	docs:          []Doc,
	encode:        Encoder, // literal field encoder, required by rebuild and sync
}

// A private directory the caller opened without following links. path is used
// only to name the Hako files.
Dir :: struct {
	fd:   i32,
	path: string,
}

Failure :: enum u8 {
	None,
	Invalid, // malformed target or path
	Busy, // a writer, publisher or pin holds the directory
	Missing, // no published head
	Corrupt, // a file, manifest or head failed validation
	Inaccessible, // not private, linked or foreign
	Stale, // the sources, grant or base changed
	Refused, // sync was refused by policy
	Interrupted,
	Allocation,
	Too_Large,
	Engine,
	Uncertain, // the head rename happened but its durability is unknown
}

// Descriptor operations a test can make report a failure. The operation itself
// still runs, so every descriptor is released exactly once.
Fault_Site :: enum u8 {
	Parent_Flush,
	Stage_Write, // the flush of a staged file, named by its first stage name
	Manifest_Close,
	Copy_Source_Close, // named by the copied database
	Copy_Target_Close,
	Head_Read, // the read of the head, named HEAD_NAME
	Head_Close,
	Validation_Close, // the manifest and each database of a published generation
	Seal_Close, // each database of the new generation, hashed for its manifest
}

// Test points for real fault injection. A hook that returns true makes the
// operation fail at that point and leaves every file as a crash would.
Phase :: enum u8 {
	After_Literal,
	After_Word,
	Before_Rename,
	After_Rename,
}

Hooks :: struct {
	data:      rawptr,
	fail:      proc(data: rawptr, p: Phase) -> bool,
	// Called under the publication lock. False means a source pin or the grant moved.
	recheck:   proc(data: rawptr) -> bool,
	// Optional final source check after staging and the before-rename hook.
	before_install: proc(data: rawptr) -> bool,
	cancelled: proc(data: rawptr) -> bool,
	// Lowers SWEEP_BUDGET for a test, zero for the real bound.
	sweep_budget: int,
	// Called with each id of the older sweep before it is examined.
	swept:     proc(data: rawptr, id: u64),
	// Called once the new sweep position is staged, before it is installed.
	installing: proc(data: rawptr),
	// True makes the named operation report a failure.
	faults:     proc(data: rawptr, site: Fault_Site, name: string) -> bool,
}

Report :: struct {
	generation: u64,
	docs:       int,
	upserted:   int, // postings written, per mode
	removed:    int, // postings removed, per mode
	unchanged:  bool, // identical sync: no generation, no head write
	bytes:      i64, // both Hako files
}

Info :: struct {
	generation: u64,
	vector:     policy.Vector,
	docs:       int,
	bytes:      i64,
}

failure_text :: proc "contextless" (f: Failure) -> string {
	switch f {
	case .None: return ""
	case .Invalid: return "invalid index request"
	case .Busy: return "the index is busy"
	case .Missing: return "no index has been published"
	case .Corrupt: return "the index is corrupt"
	case .Inaccessible: return "the index directory is not private or contains linked files"
	case .Stale: return "the index or its sources changed"
	case .Refused: return "the index cannot be advanced safely, rebuild it"
	case .Interrupted: return "interrupted"
	case .Allocation: return "out of memory"
	case .Too_Large: return "the index is too large"
	case .Engine: return "the search engine failed"
	case .Uncertain: return "publication is uncertain, run status and retry"
	}
	return "failed"
}

engine_failure :: proc "contextless" (e: hako.Error) -> Failure {
	#partial switch e {
	case .None: return .None
	case .Allocation: return .Allocation
	case .Invalid: return .Invalid
	}
	return .Engine
}
