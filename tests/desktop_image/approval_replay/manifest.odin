package main

import "core:strings"
import dd "../../../odin/desktopdelivery"

Corpus :: enum { Invalid, Directed, Continuation, Seeded }

Entry :: struct {
	name: string,
	rows, bytes: u64,
	sha256: dd.Digest,
}

Expected :: struct {
	name: string,
	rows: u64,
}

Limits :: struct {
	count, depth: int,
	manifest_bytes, trace_bytes, trace_rows, bytes, rows: u64,
}

Pin :: struct {
	corpus: Corpus,
	key, manifest: dd.Digest,
	limits: Limits,
	// Names include the .itf.json suffix and follow the independent inventory.
	order: []Expected,
}

Issue :: struct {
	err: dd.Error,
	stage, field: string,
	entry, row: int,
}

Result :: struct {
	matched: bool,
	first, cleanup: Issue,
}

@(private)
APPROVAL_DIRECTED_COUNT :: 1184
@(private)
APPROVAL_CONTINUATION_COUNT :: 60
@(private)
APPROVAL_SEEDED_COUNT :: 1000
@(private)
APPROVAL_SEEDED_TRACE_ROWS :: 1025

@(private)
MANIFEST_NAME_BYTES :: 255
@(private)
MANIFEST_LINE_BYTES :: 512 // Includes LF.
@(private)
MANIFEST_BYTES :: APPROVAL_DIRECTED_COUNT * MANIFEST_LINE_BYTES
@(private)
MANIFEST_TRACE_SUFFIX :: ".itf.json"

// Returns the decoded prefix in wire order. Names borrow immutable data for
// its lifetime. Failure returns zero and clears the prefix written by this
// call. Both manifest operations use only caller storage.
decode_manifest :: proc(data: []u8, entries: []Entry) -> (int, dd.Error) {
	count, issue := decode_manifest_entries(data, entries)
	return count, issue.err
}

// Validates the independent pin before examining data, then checks the exact
// bytes before decoding. On success the decoded prefix has pin.limits.count
// entries, with the same borrowing contract as decode_manifest. On failure
// no prefix is published. Issue.entry is zero-based, or -1 for a global
// failure. Manifest errors have no trace row and use Issue.row = -1.
check_manifest :: proc(data: []u8, entries: []Entry, pin: ^Pin) -> Issue {
	if issue := validate_manifest_pin(pin); issue.err != .None do return issue
	if u64(len(data)) != pin.limits.manifest_bytes {
		return manifest_issue(.Pin, "Manifest", "manifest_bytes")
	}
	if dd.digest_bytes(data) != pin.manifest {
		return manifest_issue(.Pin, "Manifest", "sha256")
	}

	count, issue := decode_manifest_entries(data, entries)
	if issue.err != .None do return issue
	issue = check_manifest_entries(entries[:count], pin)
	if issue.err != .None {
		for &entry in entries[:count] do entry = {}
	}
	return issue
}

@(private)
manifest_issue :: proc(err: dd.Error, stage, field: string, entry: int = -1) -> Issue {
	return {err, stage, field, entry, -1}
}

@(private)
decode_manifest_entries :: proc(data: []u8, entries: []Entry) -> (int, Issue) {
	if len(data) == 0 do return 0, manifest_issue(.Invalid, "Manifest_Decode", "manifest_bytes")
	if len(data) > MANIFEST_BYTES {
		return 0, manifest_issue(.Bounds, "Manifest_Decode", "manifest_bytes")
	}

	count := 0
	complete := false
	defer if !complete {
		for &entry in entries[:count] do entry = {}
	}

	start := 0
	for value, offset in data {
		if offset - start >= MANIFEST_LINE_BYTES {
			return 0, manifest_issue(.Bounds, "Manifest_Decode", "line", count)
		}
		if value != '\n' do continue
		if count == APPROVAL_DIRECTED_COUNT {
			return 0, manifest_issue(.Bounds, "Manifest_Decode", "count", count)
		}

		entry, err, field := decode_approval_manifest_line(string(data[start:offset]))
		if err != .None do return 0, manifest_issue(err, "Manifest_Decode", field, count)
		for previous in entries[:count] {
			if previous.name == entry.name {
				return 0, manifest_issue(.Identity, "Manifest_Decode", "name", count)
			}
		}
		if count == len(entries) {
			return 0, manifest_issue(.Allocation, "Manifest_Decode", "entries", count)
		}
		entries[count] = entry
		count += 1
		start = offset + 1
	}
	if start != len(data) do return 0, manifest_issue(.Invalid, "Manifest_Decode", "line", count)
	complete = true
	return count, {}
}

@(private)
decode_approval_manifest_line :: proc(line: string) -> (Entry, dd.Error, string) {
	rows, tab_rows, after_rows := strings.partition(line, "\t")
	name, tab_name, after_name := strings.partition(after_rows, "\t")
	size, tab_size, hex := strings.partition(after_name, "\t")
	if tab_rows == "" || tab_name == "" || tab_size == "" do return {}, .Invalid, "line"

	entry := Entry{name = name}
	err: dd.Error
	entry.rows, err = manifest_decimal(rows)
	if err != .None do return {}, err, "rows"
	if err = manifest_name_error(name); err != .None do return {}, err, "name"
	entry.bytes, err = manifest_decimal(size)
	if err != .None do return {}, err, "bytes"

	if len(hex) != 2 * len(entry.sha256) do return {}, .Invalid, "sha256"
	for digit, index in transmute([]u8)hex {
		nibble: u8
		switch {
		case digit >= '0' && digit <= '9': nibble = digit - '0'
		case digit >= 'a' && digit <= 'f': nibble = digit - 'a' + 10
		case: return {}, .Invalid, "sha256"
		}
		byte_index := index / 2
		entry.sha256[byte_index] = (entry.sha256[byte_index] << 4) | nibble
	}
	return entry, .None, ""
}

@(private)
manifest_decimal :: proc(value: string) -> (u64, dd.Error) {
	if len(value) == 0 || value[0] == '0' do return 0, .Invalid
	number: u64
	for digit in transmute([]u8)value {
		if digit < '0' || digit > '9' do return 0, .Invalid
		amount := u64(digit - '0')
		if number > (max(u64) - amount) / 10 do return 0, .Bounds
		number = number * 10 + amount
	}
	return number, .None
}

@(private)
manifest_name_error :: proc(name: string) -> dd.Error {
	if len(name) > MANIFEST_NAME_BYTES do return .Bounds
	if len(name) <= len(MANIFEST_TRACE_SUFFIX) || !strings.has_suffix(name, MANIFEST_TRACE_SUFFIX) {
		return .Invalid
	}
	for byte in transmute([]u8)name[:len(name) - len(MANIFEST_TRACE_SUFFIX)] {
		if !(byte >= 'a' && byte <= 'z') && !(byte >= '0' && byte <= '9') && byte != '_' {
			return .Invalid
		}
	}
	return .None
}

@(private)
validate_manifest_pin :: proc(pin: ^Pin) -> Issue {
	stage :: "Manifest_Pin"
	if pin == nil do return manifest_issue(.Authority, stage, "pin")

	count: int
	switch pin.corpus {
	case .Directed: count = APPROVAL_DIRECTED_COUNT
	case .Continuation: count = APPROVAL_CONTINUATION_COUNT
	case .Seeded: count = APPROVAL_SEEDED_COUNT
	case .Invalid: count = 0
	}
	if count == 0 do return manifest_issue(.Authority, stage, "corpus")
	if pin.key == {} do return manifest_issue(.Authority, stage, "key")
	if pin.manifest == {} do return manifest_issue(.Authority, stage, "sha256")

	limits := pin.limits
	if limits.count != count do return manifest_issue(.Authority, stage, "count")
	if len(pin.order) != count do return manifest_issue(.Authority, stage, "order")
	if limits.depth <= 0 do return manifest_issue(.Authority, stage, "depth")
	if limits.manifest_bytes == 0 || limits.manifest_bytes > u64(count * MANIFEST_LINE_BYTES) {
		return manifest_issue(.Authority, stage, "manifest_bytes")
	}
	// One trace reaches the pinned maximum. Every other trace has at least one byte.
	if limits.bytes < u64(count) || limits.trace_bytes == 0 ||
	   limits.trace_bytes > limits.bytes - u64(count - 1) {
		return manifest_issue(.Authority, stage, "trace_bytes")
	}
	if limits.trace_rows == 0 ||
	   (pin.corpus == .Seeded && limits.trace_rows > APPROVAL_SEEDED_TRACE_ROWS) {
		return manifest_issue(.Authority, stage, "trace_rows")
	}

	total_rows, largest_rows: u64
	for expected, index in pin.order {
		if err := manifest_name_error(expected.name); err != .None {
			return manifest_issue(err, stage, "name", index)
		}
		for previous in pin.order[:index] {
			if previous.name == expected.name do return manifest_issue(.Identity, stage, "name", index)
		}
		if expected.rows == 0 do return manifest_issue(.Authority, stage, "rows", index)
		if expected.rows > limits.trace_rows {
			return manifest_issue(.Authority, stage, "trace_rows", index)
		}
		if expected.rows > max(u64) - total_rows {
			return manifest_issue(.Bounds, stage, "rows", index)
		}
		total_rows += expected.rows
		largest_rows = max(largest_rows, expected.rows)
	}
	if total_rows != limits.rows do return manifest_issue(.Authority, stage, "rows")
	if largest_rows != limits.trace_rows do return manifest_issue(.Authority, stage, "trace_rows")
	return {}
}

@(private)
check_manifest_entries :: proc(entries: []Entry, pin: ^Pin) -> Issue {
	stage :: "Manifest_Order"
	limits := pin.limits
	if len(entries) != limits.count do return manifest_issue(.Membership, stage, "count")

	total_bytes, largest_trace: u64
	for entry, index in entries {
		expected := pin.order[index]
		if entry.name != expected.name do return manifest_issue(.Identity, stage, "name", index)
		if entry.rows != expected.rows do return manifest_issue(.Membership, stage, "rows", index)
		if entry.bytes > limits.trace_bytes {
			return manifest_issue(.Membership, stage, "trace_bytes", index)
		}
		if entry.bytes > max(u64) - total_bytes {
			return manifest_issue(.Bounds, stage, "bytes", index)
		}
		total_bytes += entry.bytes
		largest_trace = max(largest_trace, entry.bytes)
	}
	// The position-by-position match carries over the checked row total and
	// maximum from the independent order. Byte totals and maxima come from
	// the byte counts supplied on the wire.
	if total_bytes != limits.bytes do return manifest_issue(.Membership, stage, "bytes")
	if largest_trace != limits.trace_bytes do return manifest_issue(.Membership, stage, "trace_bytes")
	return {}
}
