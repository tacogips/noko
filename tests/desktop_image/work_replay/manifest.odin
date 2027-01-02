package main

import "core:strings"
import dd "../../../odin/desktopdelivery"

Entry :: struct {
	name: string,
	rows, bytes: u64,
	sha256: dd.Digest,
}

Corpus :: enum { Invalid, Directed, Seeded }

DIRECTED_ENTRIES :: 1062
SEEDED_ENTRIES :: 1000
DIRECTED_ROWS :: 16469
SEEDED_ROWS_PER_ENTRY :: 1025
MANIFEST_NAME_BYTES :: 255
MANIFEST_LINE_BYTES :: 512 // Includes LF.
MANIFEST_BYTES :: DIRECTED_ENTRIES * MANIFEST_LINE_BYTES

// Names include the retained .itf.json suffix. Supply these from the
// independently approved W declaration inventory in declaration order.
Directed_Trace :: struct {
	name: string,
	rows: u64,
}

@(private)
TRACE_SUFFIX :: ".itf.json"

@(private)
DIRECTED_SUFFIX :: "_run" + TRACE_SUFFIX

// Decodes the four columns in wire order. Names borrow data while it is
// alive and unchanged. Success fills the returned prefix of entries. On
// failure the count is zero and any entries written by this call are cleared.
// A short caller buffer is .Allocation. This procedure never allocates.
decode_manifest :: proc(data: []u8, entries: []Entry) -> (int, dd.Error) {
	if len(data) == 0 do return 0, .Invalid
	if len(data) > MANIFEST_BYTES do return 0, .Bounds

	count := 0
	published := false
	defer if !published {
		for &entry in entries[:count] do entry = {}
	}

	start := 0
	for value, offset in data {
		if offset - start >= MANIFEST_LINE_BYTES do return 0, .Bounds
		if value != '\n' do continue
		if count == DIRECTED_ENTRIES do return 0, .Bounds
		entry, err := decode_manifest_line(string(data[start:offset]))
		if err != .None do return 0, err
		if count == len(entries) do return 0, .Allocation
		entries[count] = entry
		count += 1
		start = offset + 1
	}
	if start != len(data) do return 0, .Invalid
	published = true
	return count, .None
}

@(private)
decode_manifest_line :: proc(line: string) -> (Entry, dd.Error) {
	rows, sep1, after_rows := strings.partition(line, "\t")
	name, sep2, after_name := strings.partition(after_rows, "\t")
	size, sep3, hex := strings.partition(after_name, "\t")
	if sep1 == "" || sep2 == "" || sep3 == "" do return {}, .Invalid
	if len(name) > MANIFEST_NAME_BYTES do return {}, .Bounds
	if !manifest_basename(name) do return {}, .Invalid

	entry := Entry{name = name}
	err: dd.Error
	entry.rows, err = manifest_decimal(rows)
	if err != .None do return {}, err
	entry.bytes, err = manifest_decimal(size)
	if err != .None do return {}, err
	if len(hex) != 2 * len(entry.sha256) do return {}, .Invalid
	for digit, index in transmute([]u8)hex {
		nibble: u8
		switch {
		case digit >= '0' && digit <= '9': nibble = digit - '0'
		case digit >= 'a' && digit <= 'f': nibble = digit - 'a' + 10
		case: return {}, .Invalid
		}
		byte_index := index / 2
		entry.sha256[byte_index] = (entry.sha256[byte_index] << 4) | nibble
	}
	return entry, .None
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
manifest_basename :: proc(name: string) -> bool {
	if len(name) <= len(TRACE_SUFFIX) || !strings.has_suffix(name, TRACE_SUFFIX) do return false
	for char in transmute([]u8)name[:len(name) - len(TRACE_SUFFIX)] {
		if !(char >= 'a' && char <= 'z') && !(char >= '0' && char <= '9') && char != '_' {
			return false
		}
	}
	return true
}

// Checks one decoded list against W's structural inventory. .Identity
// denotes a name or ordinal mismatch, .Membership a count or row mismatch,
// and .Authority a missing directed inventory. Supply nil for the directed
// inventory with .Seeded. Both the manifest pin and the original trace
// evidence must be verified separately.
validate_manifest :: proc(entries: []Entry, corpus: Corpus, directed: []Directed_Trace) -> dd.Error {
	expected_count, expected_total: int
	switch corpus {
	case .Directed:
		if len(directed) != DIRECTED_ENTRIES do return .Authority
		expected_count, expected_total = DIRECTED_ENTRIES, DIRECTED_ROWS
	case .Seeded:
		if len(directed) != 0 do return .Invalid
		expected_count, expected_total = SEEDED_ENTRIES, SEEDED_ENTRIES * SEEDED_ROWS_PER_ENTRY
	case .Invalid:
		return .Invalid
	}
	if len(entries) != expected_count do return .Membership

	rows, bytes: u64
	for entry, index in entries {
		if len(entry.name) > MANIFEST_NAME_BYTES do return .Bounds
		if !manifest_basename(entry.name) || entry.rows == 0 || entry.bytes == 0 do return .Invalid

		expected_rows := u64(SEEDED_ROWS_PER_ENTRY)
		switch corpus {
		case .Seeded:
			stem := entry.name[:len(entry.name) - len(TRACE_SUFFIX)]
			ordinal, valid := manifest_ordinal(stem, 3, false)
			if !valid do return .Invalid
			if ordinal != index do return .Identity
		case .Directed:
			ordinal, valid := directed_ordinal(entry.name)
			if !valid do return .Invalid
			expected := directed[index]
			if ordinal != index + 1 || entry.name != expected.name do return .Identity
			expected_rows = expected.rows
		case .Invalid:
			return .Invalid
		}
		if entry.rows != expected_rows do return .Membership
		if entry.rows > max(u64) - rows || entry.bytes > max(u64) - bytes do return .Bounds
		rows += entry.rows
		bytes += entry.bytes
	}
	if rows != u64(expected_total) do return .Membership
	return .None
}

@(private)
manifest_ordinal :: proc(stem: string, width: int, padded: bool) -> (int, bool) {
	if len(stem) == 0 || len(stem) > width do return 0, false
	if padded && len(stem) != width do return 0, false
	if !padded && len(stem) > 1 && stem[0] == '0' do return 0, false
	value := 0
	for digit in transmute([]u8)stem {
		if digit < '0' || digit > '9' do return 0, false
		value = value * 10 + int(digit - '0')
	}
	return value, true
}

@(private)
directed_ordinal :: proc(name: string) -> (int, bool) {
	if !strings.has_prefix(name, "iwc_") || !strings.has_suffix(name, DIRECTED_SUFFIX) {
		return 0, false
	}
	end := len(name) - len(DIRECTED_SUFFIX)
	if end < len("iwc_") do return 0, false
	operation, sep1, rest := strings.partition(name[len("iwc_"):end], "_")
	prefix, sep2, labels := strings.partition(rest, "_")
	if sep1 == "" || sep2 == "" || len(prefix) != 1 || len(labels) < len("a_0001") {
		return 0, false
	}
	last_prefix: u8
	switch operation {
	case "produce": last_prefix = '3'
	case "verify": last_prefix = '2'
	case "handoff": last_prefix = '4'
	case: return 0, false
	}
	if prefix[0] < '0' || prefix[0] > last_prefix do return 0, false

	separator := len(labels) - len("_0001")
	if labels[separator] != '_' do return 0, false
	at_word_start := true
	for char in transmute([]u8)labels[:separator] {
		if at_word_start && (char < 'a' || char > 'z') do return 0, false
		at_word_start = char == '_'
	}
	if at_word_start do return 0, false
	return manifest_ordinal(labels[separator+1:], 4, true)
}

// Compares the digest of the exact ordered wire bytes against a trusted
// external pin. A match says only that these are the pinned bytes.
verify_manifest_digest :: proc(data: []u8, trusted_digest: dd.Digest) -> dd.Error {
	if len(data) == 0 do return .Invalid
	if len(data) > MANIFEST_BYTES do return .Bounds
	if dd.digest_bytes(data) != trusted_digest do return .Pin
	return .None
}
