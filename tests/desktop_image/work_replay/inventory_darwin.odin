#+vet explicit-allocators

package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

INVENTORY_REVISION :: "0031f15b169ada2d912124c310607a71f65e4475"
INVENTORY_RAVEN_REVISION :: "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
INVENTORY_DIRECTED_DATA :: #load("inventory_directed.tsv", string)

Inventory_Pin :: struct {
	digest, key: string,
	manifest_bytes: int,
	limits: Retained_Input_Limits,
}

// Only this table selects the entry point's pins. The retained reader's
// independent limits must agree before any input descriptor is touched.
inventory_pin :: proc(corpus: Corpus) -> Inventory_Pin {
	switch corpus {
	case .Directed:
		return {"1c4e075940a173a3877ad75864e100de9da2820cff39cbbe276abe5c42fc9c4b",
			"540cf29687cb9cb1c3092a7d76f895446493b1b458597e620f84f2bdd392d514",
			128996, {1062, 12095, 16469, 35, 5880113}}
	case .Seeded:
		return {"526eac969d24101438d94d3aa20c59c0ff87cd8de584846dd2d70105a1f226bc",
			"8d8120b559a1abf98422c849277f5a0d12c6b1ab1d9ef5bdc808342246a5b031",
			89890, {1000, 346681, 1025000, 1025, 346524099}}
	case .Invalid:
		return {}
	}
	return {}
}

Inventory_Request :: struct {
	corpus: Corpus,
	manifest, directory: string,
}

Inventory_Parents :: struct {
	manifest, corpus: posix.FD,
}

Inventory_Issue :: struct {
	error: dd.Error,
	stage: string,
	index: int, // Zero-based manifest position (or argv position for Arguments).
}

Inventory_Result :: struct {
	first, cleanup: Inventory_Issue,
	matched: bool,
}

inventory_issue :: proc(error: dd.Error, stage: string, index: int = -1) -> Inventory_Issue {
	return {error, stage, index}
}

inventory_record :: proc(result: ^Inventory_Result, issue: Inventory_Issue) {
	if issue.error != .None && result.first.error == .None do result.first = issue
}

inventory_cleanup :: proc(result: ^Inventory_Result, issue: Inventory_Issue) {
	if issue.error == .None do return
	if result.cleanup.error == .None do result.cleanup = issue
	inventory_record(result, issue)
}

inventory_leaf :: proc(leaf: string) -> dd.Error {
	if len(leaf) > MANIFEST_NAME_BYTES do return .Bounds
	if leaf == "" || leaf == "." || leaf == ".." do return .Invalid
	for byte in transmute([]u8)leaf {
		if byte <= 0x20 || byte >= 0x7f || byte == '/' do return .Invalid
	}
	return .None
}

inventory_request :: proc(args: []string) -> (request: Inventory_Request, issue: Inventory_Issue) {
	if len(args) == 0 do return {}, inventory_issue(.Invalid, "Arguments")
	switch args[0] {
	case "candidate", "replay":
		return {}, inventory_issue(.Unsupported, "Field_Fixture_Inventory", 0)
	case "inventory":
	case:
		return {}, inventory_issue(.Invalid, "Arguments", 0)
	}
	if len(args) != 5 do return {}, inventory_issue(.Invalid, "Arguments")

	corpus: Corpus
	switch args[1] {
	case "directed": corpus = .Directed
	case "seeded": corpus = .Seeded
	case: return {}, inventory_issue(.Invalid, "Arguments", 1)
	}
	request.corpus = corpus
	pin := inventory_pin(corpus)
	if args[2] != pin.digest do return request, inventory_issue(.Pin, "Caller_Pin", 2)
	for index in 3 ..< 5 {
		if err := inventory_leaf(args[index]); err != .None {
			return request, inventory_issue(err, "Arguments", index)
		}
	}
	if pin.limits != retained_limits(corpus) ||
	   pin.manifest_bytes <= 0 || pin.manifest_bytes > pin.limits.count * MANIFEST_LINE_BYTES {
		return request, inventory_issue(.Unsupported, "Evidence_Pin")
	}
	return {corpus, args[3], args[4]}, {}
}

// Parse only the independently extracted ROWS and retained basename pairs.
// The table lives in the executable and never comes from a runtime input.
inventory_directed :: proc(data: string, entries: []Directed_Trace) -> Inventory_Issue {
	if len(entries) != DIRECTED_ENTRIES do return inventory_issue(.Unsupported, "Directed_Declarations")
	remaining := data
	total: u64
	for &entry, index in entries {
		line, lf, after := strings.partition(remaining, "\n")
		rows, tab, name := strings.partition(line, "\t")
		number, err := manifest_decimal(rows)
		ordinal, valid := directed_ordinal(name)
		if lf == "" || tab == "" || len(line) >= MANIFEST_LINE_BYTES ||
		   len(name) > MANIFEST_NAME_BYTES || !manifest_basename(name) ||
		   err != .None || number > retained_limits(.Directed).trace_rows ||
		   !valid || ordinal != index + 1 {
			return inventory_issue(.Unsupported, "Directed_Declarations", index)
		}
		entry = {name, number}
		remaining = after
		total += number
	}
	if remaining != "" || total != DIRECTED_ROWS do return inventory_issue(.Unsupported, "Directed_Declarations")
	return {}
}

inventory_decode :: proc(source: []u8, expected_digest: dd.Digest, entries: []Entry,
	corpus: Corpus, directed: []Directed_Trace,
) -> Inventory_Issue {
	if err := verify_manifest_digest(source, expected_digest); err != .None {
		return inventory_issue(err, "Manifest_Digest")
	}
	count, err := decode_manifest(source, entries)
	if err != .None {
		return inventory_issue(err, "Manifest_Decode", inventory_decode_index(source, len(entries)))
	}
	if err = validate_manifest(entries[:count], corpus, directed); err != .None {
		return inventory_issue(err, "Manifest_Structure", inventory_structure_index(entries[:count], corpus, directed))
	}
	return {}
}

// The reviewed decoder returns a whole-manifest result. On error use its
// same line decoder to recover the first location without publishing entries.
inventory_decode_index :: proc(data: []u8, capacity: int) -> int {
	if len(data) == 0 || len(data) > MANIFEST_BYTES do return -1
	start, index := 0, 0
	for byte, offset in data {
		if offset - start >= MANIFEST_LINE_BYTES do return index
		if byte != '\n' do continue
		if index >= DIRECTED_ENTRIES || index >= capacity do return index
		if _, err := decode_manifest_line(string(data[start:offset])); err != .None do return index
		index += 1
		start = offset + 1
	}
	return index if start != len(data) else -1
}

inventory_structure_index :: proc(entries: []Entry, corpus: Corpus, directed: []Directed_Trace) -> int {
	if len(entries) != retained_limits(corpus).count do return -1
	if corpus == .Directed && len(directed) != len(entries) do return -1
	rows, bytes: u64
	for entry, index in entries {
		expected_rows := u64(SEEDED_ROWS_PER_ENTRY)
		if corpus == .Directed {
			if entry.name != directed[index].name do return index
			expected_rows = directed[index].rows
		} else {
			stem := entry.name[:len(entry.name) - len(TRACE_SUFFIX)]
			ordinal, valid := manifest_ordinal(stem, 3, false)
			if !valid || ordinal != index do return index
		}
		if entry.rows != expected_rows || entry.rows > max(u64) - rows ||
		   entry.bytes > max(u64) - bytes {
			return index
		}
		rows += entry.rows
		bytes += entry.bytes
	}
	return -1
}

// Decode the approved literal digest with the same lowercase wire grammar
// used by the manifest. The request bytes are never used as a trusted digest.
inventory_binary_digest :: proc(pin: Inventory_Pin) -> (dd.Digest, dd.Error) {
	line: [96]u8
	wire := fmt.bprintf(line[:], "1\t0.itf.json\t1\t%s", pin.digest)
	entry, err := decode_manifest_line(wire)
	return entry.sha256, err
}

inventory_command :: proc(args: []string, parents: Inventory_Parents, allocator: mem.Allocator) -> (Corpus, Inventory_Result) {
	request, issue := inventory_request(args)
	if issue.error != .None do return request.corpus, {first = issue}

	// Called only after syntax and caller pin validation. The two descriptors
	// now belong to this invocation and are closed once, in reverse order.
	result := inventory_observe(request, parents, inventory_pin(request.corpus), allocator)
	inventory_close_parents(&result, parents)
	result.matched = result.first.error == .None
	return request.corpus, result
}

inventory_exit :: proc(result: Inventory_Result) -> int {
	if result.matched && result.first.error == .None && result.cleanup.error == .None do return 0
	#partial switch result.first.error {
	case .Unsupported, .Allocation, .IO, .Authority, .None:
		return 3
	case:
		return 2
	}
}

main :: proc() {
	args := os.args[1:] if len(os.args) > 0 else nil
	corpus, result := inventory_command(args, {3, 4}, context.allocator)
	if posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN) == auto_cast posix.SIG_ERR do os.exit(3)
	if !inventory_write_report(1, corpus, result) do os.exit(3)
	os.exit(inventory_exit(result))
}
