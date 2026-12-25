// Pure value layer of the local Anydoc connector. No filesystem, host, process or
// vendor imports: every decision here is a function of values and replayable.
// See contract.md for the format parity matrix and the honest open list.
package anydoc

import "base:runtime"

// Seeded defects for the negative controls in tests/anydoc/check.py. Empty in every
// real build; the gate compiles with a name and requires the matching test to fail.
MUTANT :: #config(ANYDOC_MUTANT, "")

Format :: enum u8 {
	Unknown,
	Csv,
	Text,
	Markdown,
	Rtf,
	Pdf,
	Epub, // produced only by the local Darwin adapter, never by the pure layer
	// Office formats, selected by office_candidate in the local adapter and converted by
	// odin/anydoc/office. Append only: workerhost sends these numbers.
	Doc,
	Docx,
	Ppt,
	Pptx,
	Excel,
	Odt,
	Ods,
	Odp,
}

Operation :: enum u8 {
	Detect,
	Convert,
}

// Stop commits the first failing item and ends the batch. Continue advances.
Policy :: enum u8 {
	Stop,
	Continue,
}

// Closed per-item failure kinds. Never carries a path, excerpt, OS or parser message.
Failure :: enum u8 {
	None,
	Denied,
	Invalid,
	Io,
	Unsupported,
	Malformed,
	Encrypted,
	Missing_Text,
	Limit,
	Allocation,
}

// Whole-batch rejection, decided before any input is statted or opened.
Reject :: enum u8 {
	None,
	No_Grant,
	Bad_Operation,
	Bad_Policy,
	Bad_Limits,
	Bad_Count,
	Bad_Name,
	Duplicate_Name,
	Override,
	Bad_Directory,
	Allocation,
}

// Overrides that the package refuses outright. Any bit, known or not, rejects the batch.
Override :: enum u8 {
	Converter,
	Url,
	Provider,
	Environment,
	Shell,
}
Overrides :: bit_set[Override;u8]

Limits :: struct {
	documents:          u64, // names per batch
	input_bytes:        u64, // per item
	markdown_bytes:     u64, // per item
	batch_input_bytes:  u64,
	batch_output_bytes: u64,
	work:               u64, // units: bytes scanned per pass, rendered bytes, cells, PDF units
	reads:              u64, // read attempts per batch, retries included
}

DEFAULT_LIMITS :: Limits {
	documents          = 10,
	input_bytes        = 25_000_000,
	markdown_bytes     = 1_000_000,
	batch_input_bytes  = 256_000_000,
	batch_output_bytes = 8_000_000,
	work               = 1_024_000_000,
	reads              = 16_384,
}

CEILING_LIMITS :: Limits {
	documents          = 50,
	input_bytes        = 256_000_000,
	markdown_bytes     = 8_000_000,
	batch_input_bytes  = 256_000_000,
	batch_output_bytes = 8_000_000,
	work               = 1_024_000_000,
	reads              = 16_384,
}

MAX_NAME_BYTES :: 255
PDF_BATCH_PAGES :: u64(1_000)
PDF_PAGE_UNITS :: u64(1_000_000)
DETECT_HEAD_BYTES :: 8

// Borrowed by the caller for the whole run. Names are leaf names of direct children
// of the granted directory.
Request :: struct {
	operation: Operation,
	policy:    Policy,
	limits:    Limits,
	overrides: Overrides,
	names:     []string,
}

// One completed index. `markdown` borrows the owning Batch arena and is empty for
// Detect and for failures.
Item :: struct {
	format:      Format,
	failure:     Failure,
	input_bytes: u64,
	markdown:    []u8,
	truncated:   bool,
}

Reason :: enum u8 {
	None,
	Complete,
	Stopped,
	Cancelled,
}

// The batch owns `items` and `arena`; one batch_release with the recorded allocator
// frees both. Copies borrow. Only items[:completed] are results.
Batch :: struct {
	items:     []Item,
	arena:     []u8,
	allocator: runtime.Allocator,
	completed: int,
	succeeded: int,
	failed:    int,
	reason:    Reason,
	budget:    Budget,
}

// Allocate result slots (zeroed) and the one fixed output arena. The arena never grows.
batch_make :: proc(slots: int, arena_bytes: int, allocator: runtime.Allocator) -> (b: Batch, ok: bool) {
	if slots < 0 || arena_bytes < 0 {return {}, false}
	items, err := make([]Item, slots, allocator)
	if err != nil {return {}, false}
	arena: []u8
	if arena_bytes > 0 {
		arena, err = make([]u8, arena_bytes, allocator)
		if err != nil {
			delete(items, allocator)
			return {}, false
		}
	}
	return Batch{items = items, arena = arena, allocator = allocator}, true
}

// Release exactly once. Tolerates a zero batch and repeated calls.
batch_release :: proc(b: ^Batch) {
	if b == nil {return}
	if b.items != nil {delete(b.items, b.allocator)}
	if b.arena != nil {delete(b.arena, b.allocator)}
	b^ = {}
}

// The completed prefix, in request order.
batch_results :: proc(b: Batch) -> []Item {
	return b.items[:b.completed]
}
