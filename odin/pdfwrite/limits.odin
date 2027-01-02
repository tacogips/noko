// Package pdfwrite rewrites bounded PDF files: bytes in, bytes out.
//
// Contract: docs/migration/noko-pdf-write.md. No file, process or framework
// call is made here. The effect shell is odin/pdfcli.
//
// PDF_WRITE_MUTANT is a build-time seed for the negative controls of
// verify:pdf-write. It is 0 in every shipped build.
//   1 Seal accepts a short batch
//   2 a refused rename is a commit
//   3 a reference to a page that was not picked is numbered instead of null
//   4 the xref offset is one too high
//   5 the AES-128 object key uses the source object number
package pdfwrite

PDF_WRITE_MUTANT :: #config(PDF_WRITE_MUTANT, 0)

MAX_INPUTS       :: 64
MAX_INPUT_TOTAL  :: 256 << 20 // each input is already at most 64 MiB
MAX_SLOTS        :: 500_000 // highest object number + 1, per command total
MAX_PAGES        :: 10_000 // document pages, and pages of one output
MAX_PARTS        :: 1_000
MAX_LIST_BYTES   :: 65_536
MAX_LIST_NUMBER  :: 100_000
MAX_NODES        :: 8_000_000
MAX_DEPTH        :: 64
MAX_TREE_NODES   :: 200_000
MAX_SECTIONS     :: 1_024
MAX_XREF_ENTRIES :: 2_000_000
MAX_DECODED      :: 256 << 20 // xref and object streams, per command
MAX_PART_BYTES   :: 512 << 20
MAX_TOTAL_BYTES  :: 4 << 30
// Work that repeated references can multiply, each per command over all parts.
MAX_PROBES       :: 1 << 26 // dictionary pairs scanned to classify annotations
MAX_FORM_VISITS  :: 1 << 25 // form field references scheduled or examined
MAX_HOPS         :: 1 << 27 // steps followed from destinations
MAX_DEST_PROBES  :: 1 << 27 // dictionary pairs compared to read a destination or action

Status :: enum u8 {
	Ok,
	Usage,
	Damaged,
	Unsupported,
	Limit,
	Password_Required,
	Wrong_Password,
	No_Memory,
	Internal,
}

// `code` is always a string literal, never input text.
Fault :: struct {
	status: Status,
	code:   string,
}

// nil is success, so `or_return` passes a fault on.
Failure :: union {
	Fault,
}

status_of :: proc "contextless" (f: Failure) -> Status {
	v, is_fault := f.(Fault)
	return v.status if is_fault else .Ok
}

code_of :: proc "contextless" (f: Failure) -> string {
	v, is_fault := f.(Fault)
	return v.code if is_fault else ""
}

// One per command, passed by pointer. `part_cap` lowers the size limit of one
// output (0 means MAX_PART_BYTES); the other counters are compared against the
// constants above, so a test can start one of them near its limit.
Budget :: struct {
	nodes, decoded, slots, entries, written: u64,
	probes, form, key_bytes, hops: u64, // key_bytes: of destination keys, to MAX_DECODED
	dest_probes: u64, // apart from probes, which count annotations only
	part_cap: u64,
}

// Adds n to `used` when the sum stays within cap. Compares by subtraction, so
// no value can wrap.
charge :: proc "contextless" (used: ^u64, n, cap: u64) -> bool {
	if used^ > cap || n > cap - used^ {
		return false
	}
	used^ += n
	return true
}

@(private)
damaged :: proc "contextless" (code: string) -> Failure {
	return Fault{status = .Damaged, code = code}
}

@(private)
unsupported :: proc "contextless" (code: string) -> Failure {
	return Fault{status = .Unsupported, code = code}
}

@(private)
limited :: proc "contextless" (code: string) -> Failure {
	return Fault{status = .Limit, code = code}
}

@(private)
no_memory :: proc "contextless" () -> Failure {
	return Fault{status = .No_Memory, code = "memory"}
}

@(private)
internal :: proc "contextless" () -> Failure {
	return Fault{status = .Internal, code = "internal"}
}

// Appends one element, reporting allocation failure.
@(private)
push :: proc(list: ^[dynamic]$T, v: T) -> bool {
	_, err := append(list, v)
	return err == nil
}

// Makes room for `more` elements after the current ones. Capacity grows by
// doubling, so many small appends copy a linear total whatever the allocator
// does with a resize. False when the sum would overflow or memory is refused;
// the list is then unchanged.
@(private)
reserve_more :: proc(list: ^[dynamic]$T, more: int) -> bool {
	if more < 0 || more > max(int) - len(list) {
		return false
	}
	need := len(list) + more
	if need <= cap(list) {
		return true
	}
	doubled := 2 * cap(list) if cap(list) <= max(int) / 2 else need
	return reserve(list, max(need, doubled)) == nil
}

@(private)
push_bytes :: proc(list: ^[dynamic]u8, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	if !reserve_more(list, len(data)) {
		return false
	}
	n, err := append(list, ..data)
	return err == nil && n == len(data)
}
