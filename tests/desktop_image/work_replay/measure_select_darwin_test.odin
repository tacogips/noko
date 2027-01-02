#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:c"
import "core:mem"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"
import q "../../../vendor/raven/quint-odin"

@(private = "file")
MEASURE_IO_ATTEMPTS :: 8

@(private)
Measure_Inputs :: struct {
	manifest, trace: Inventory_Manifest, // Same held regular-file checks for both.
	directory: Retained_Directory,
	manifest_fd, trace_fd: posix.FD,
}

// Borrows the two read-only parents and allocator for this call. The only
// published data is the owned, typed expected side of the partial measurement.
@(private)
measure_select :: proc(request: Inventory_Request, parents: Inventory_Parents,
	allocator: mem.Allocator, selection: ^Selection,
) -> Inventory_Result {
	if selection == nil do return {first = inventory_issue(.Invalid, "Selection_Output")}
	selection^ = {}

	directed := inventory_pin(.Directed)
	if !measure_plan_pins_match(request, directed, inventory_pin(.Seeded),
		INVENTORY_REVISION, INVENTORY_RAVEN_REVISION, MEASURE_W_INDEX, MEASURE_W_ENTRY) {
		return {first = inventory_issue(.Pin, "Selection_Plan")}
	}
	args := []string{"inventory", "directed", directed.digest, request.manifest, request.directory}
	parsed, issue := inventory_request(args)
	if issue.error != .None do return {first = issue}
	if parsed != request do return {first = inventory_issue(.Pin, "Selection_Request")}

	inputs := Measure_Inputs{
		manifest = {parent = parents.manifest},
		directory = {parent = parents.corpus, fd = -1},
		manifest_fd = -1,
		trace_fd = -1,
	}
	manifest_parent, err := inventory_parent(parents.manifest)
	if err != .None do return {first = inventory_issue(err, "Manifest_Parent")}
	corpus_parent, corpus_error := inventory_parent(parents.corpus)
	if corpus_error != .None do return {first = inventory_issue(corpus_error, "Corpus_Parent")}
	inputs.manifest.parent_stamp = manifest_parent

	result := measure_inventory_gate(args, parents, allocator)
	if result.first.error != .None do return result

	pending: Selection
	result = measure_collect(request, directed, corpus_parent, &inputs, allocator, &pending)
	if inputs.trace_fd >= 0 {
		recheck := measure_inventory_gate(args, parents, allocator)
		inventory_record(&result, recheck.first)
		inventory_cleanup(&result, recheck.cleanup)
		inventory_record(&result, measure_check_inputs(request, &inputs))
	}
	measure_close(&result, inputs.trace_fd, "Selection_Close_Trace", MEASURE_W_INDEX)
	measure_close(&result, inputs.directory.fd, "Selection_Close_Directory")
	measure_close(&result, inputs.manifest_fd, "Selection_Close_Manifest")
	if result.first.error == .None {
		selection^ = pending
		result.matched = true
	}
	return result
}

@(private)
measure_inventory_gate :: proc(args: []string, parents: Inventory_Parents,
	allocator: mem.Allocator,
) -> Inventory_Result {
	request, issue := inventory_request(args)
	if issue.error != .None do return {first = issue}
	if request != MEASURE_DIRECTED do return {first = inventory_issue(.Pin, "Selection_Request")}

	duplicates, result := measure_duplicate_parents(parents)
	if result.first.error != .None do return result

	// The prevalidated command consumes both duplicates, even on refusal.
	corpus: Corpus
	corpus, result = inventory_command(args, duplicates, allocator)
	if result.first.error == .None && (!result.matched || corpus != .Directed) {
		inventory_record(&result, inventory_issue(.Invalid, "Selection_Inventory"))
	}
	result.matched = false
	return result
}

@(private)
measure_duplicate_parents :: proc(parents: Inventory_Parents) -> (Inventory_Parents, Inventory_Result) {
	none := Inventory_Parents{-1, -1}
	// Check both originals before allocating a descriptor number. Otherwise
	// a duplicate of the first can occupy a stale second descriptor number.
	if err := measure_parent_access(parents.manifest); err != .None {
		return none, {first = inventory_issue(err, "Selection_Manifest_Access")}
	}
	if err := measure_parent_access(parents.corpus); err != .None {
		return none, {first = inventory_issue(err, "Selection_Corpus_Access")}
	}
	duplicates := Inventory_Parents{posix.FD(measure_fcntl(parents.manifest, .DUPFD_CLOEXEC)), -1}
	if duplicates.manifest < 0 do return none, {first = inventory_issue(.IO, "Selection_Dup_Manifest")}
	duplicates.corpus = posix.FD(measure_fcntl(parents.corpus, .DUPFD_CLOEXEC))
	if duplicates.corpus < 0 {
		result := Inventory_Result{first = inventory_issue(.IO, "Selection_Dup_Corpus")}
		measure_close(&result, duplicates.manifest, "Selection_Close_Manifest_Duplicate")
		return none, result
	}
	return duplicates, {}
}

@(private = "file")
measure_fcntl :: proc(fd: posix.FD, command: posix.FCNTL_Cmd) -> c.int {
	for _ in 0 ..< MEASURE_IO_ATTEMPTS {
		value := posix.fcntl(fd, command, c.int(0))
		if value >= 0 do return value
		if posix.errno() != .EINTR do break
	}
	return -1
}

@(private = "file")
measure_parent_access :: proc(fd: posix.FD) -> dd.Error {
	flags := measure_fcntl(fd, .GETFL)
	if flags < 0 do return .IO
	if transmute(posix.O_Flags)flags & posix.O_ACCMODE != {} do return .Authority
	return .None
}

@(private)
measure_close :: proc(result: ^Inventory_Result, fd: posix.FD, stage: string, index: int = -1) {
	if fd >= 0 && posix.close(fd) != .OK {
		inventory_cleanup(result, inventory_issue(.IO, stage, index))
	}
}

// Use the inventory's named/held checks and shape before opening a file
// whose descriptor the selector, rather than the inventory command, owns.
@(private = "file")
measure_open_regular :: proc(file: ^Inventory_Manifest, bytes: int) -> (posix.FD, dd.Error) {
	leaf := cstring(raw_data(file.leaf[:]))
	named, err := retained_stat(file.parent, leaf)
	if err != .None do return -1, err
	if err = inventory_manifest_shape(named, file.parent_stamp.dev, bytes); err != .None {
		return -1, err
	}
	file.stamp = named
	for _ in 0 ..< MEASURE_IO_ATTEMPTS {
		fd := posix.openat(file.parent, leaf, {.NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC})
		if fd >= 0 do return fd, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return -1, .Identity
		case: return -1, .IO
		}
	}
	return -1, .IO
}

@(private = "file")
measure_collect :: proc(request: Inventory_Request, pin: Inventory_Pin, corpus_parent: Retained_Stamp,
	inputs: ^Measure_Inputs, allocator: mem.Allocator, pending: ^Selection,
) -> Inventory_Result {
	copy(inputs.manifest.leaf[:], request.manifest)
	fd, err := measure_open_regular(&inputs.manifest, pin.manifest_bytes)
	if err != .None do return {first = inventory_issue(err, "Selection_Open_Manifest")}
	inputs.manifest_fd = fd
	if err = inventory_manifest_held(&inputs.manifest, fd, request.manifest); err != .None {
		return {first = inventory_issue(err, "Selection_Manifest_Before_Read")}
	}
	entry, result := measure_manifest_entry(request, pin, inputs, allocator)
	if result.first.error != .None do return result

	if err = retained_directory_open(&inputs.directory, request.directory); err != .None {
		return {first = inventory_issue(err, "Selection_Open_Directory")}
	}
	if inputs.directory.parent_stamp != corpus_parent {
		return {first = inventory_issue(.Identity, "Selection_Corpus_Parent")}
	}

	inputs.trace.parent = inputs.directory.fd
	inputs.trace.parent_stamp = inputs.directory.stamp
	copy(inputs.trace.leaf[:], entry.name)
	// The exact entry pin bounded this conversion and supplies the exact size.
	fd, err = measure_open_regular(&inputs.trace, int(entry.bytes))
	if err != .None do return {first = inventory_issue(err, "Selection_Open_Trace", MEASURE_W_INDEX)}
	inputs.trace_fd = fd
	result.first = measure_check_inputs(request, inputs)
	if result.first.error != .None do return result

	source: [MEASURE_W_ENTRY.bytes]u8
	inventory_record(&result, inventory_issue(retained_read_bytes(fd, source[:]), "Selection_Read_Trace", MEASURE_W_INDEX))
	inventory_record(&result, measure_check_inputs(request, inputs))
	if result.first.error != .None do return result

	context.allocator = allocator
	rows, row_issue := measure_read_rows(source[:], entry)
	inventory_record(&result, row_issue)
	inventory_record(&result, measure_check_inputs(request, inputs))
	if result.first.error == .None {
		candidate := Selection{rows, dd.digest_bytes(source[:]), true}
		if !measure_plan_rows_match(candidate, MEASURE_ALL_ROWS) {
			inventory_record(&result, inventory_issue(.Pin, "Selection_Expected_Rows", MEASURE_W_INDEX))
		} else {
			pending^ = candidate
		}
	}
	return result
}

@(private = "file")
measure_manifest_entry :: proc(request: Inventory_Request, pin: Inventory_Pin, inputs: ^Measure_Inputs,
	allocator: mem.Allocator,
) -> (Entry, Inventory_Result) {
	source, allocation := mem.alloc_bytes_non_zeroed(pin.manifest_bytes, align_of(u8), allocator)
	result: Inventory_Result
	entry: Entry
	if allocation != nil || len(source) != pin.manifest_bytes || raw_data(source) == nil {
		result.first = inventory_issue(.Allocation, "Selection_Read_Manifest")
	} else {
		inventory_record(&result, inventory_issue(retained_read_bytes(inputs.manifest_fd, source), "Selection_Read_Manifest"))
		inventory_record(&result, inventory_issue(inventory_manifest_held(&inputs.manifest,
			inputs.manifest_fd, request.manifest), "Selection_Manifest_After_Read"))
		if result.first.error == .None {
			entry, result.first = measure_decode_entry(request, pin, source)
		}
	}
	if raw_data(source) != nil && delete(source, allocator) != nil {
		inventory_cleanup(&result, inventory_issue(.Allocation, "Selection_Manifest_Release"))
	}
	if result.first.error != .None {
		return {}, result
	}
	return entry, result
}

// Returns an entry with a static name after authenticating the whole manifest.
@(private)
measure_decode_entry :: proc(request: Inventory_Request, pin: Inventory_Pin, source: []u8) -> (Entry, Inventory_Issue) {
	digest, err := inventory_binary_digest(pin)
	if err != .None do return {}, inventory_issue(err, "Selection_Manifest_Pin")
	directed: [DIRECTED_ENTRIES]Directed_Trace
	issue := inventory_directed(INVENTORY_DIRECTED_DATA, directed[:])
	if issue.error != .None do return {}, issue
	entries: [DIRECTED_ENTRIES]Entry
	issue = inventory_decode(source, digest, entries[:], .Directed, directed[:])
	if issue.error != .None do return {}, issue
	return measure_pin_entry(request, pin, entries[MEASURE_W_INDEX])
}

// The measured name borrows the caller's bytes through the full pin match.
// On success the returned name is backed by the equal static pin.
@(private)
measure_pin_entry :: proc(request: Inventory_Request, pin: Inventory_Pin, measured: Entry) -> (Entry, Inventory_Issue) {
	if !measure_plan_pins_match(request, pin, inventory_pin(.Seeded), INVENTORY_REVISION,
		INVENTORY_RAVEN_REVISION, MEASURE_W_INDEX, measured) {
		return {}, inventory_issue(.Pin, "Selection_Entry_Pin", MEASURE_W_INDEX)
	}
	entry := measured
	entry.name = MEASURE_W_ENTRY.name
	return entry, {}
}

@(private)
measure_check_inputs :: proc(request: Inventory_Request, inputs: ^Measure_Inputs) -> Inventory_Issue {
	if err := inventory_manifest_held(&inputs.manifest, inputs.manifest_fd, request.manifest); err != .None {
		return inventory_issue(err, "Selection_Manifest_Stability")
	}
	if err := retained_directory_check(&inputs.directory); err != .None {
		return inventory_issue(err, "Selection_Directory_Stability")
	}
	if err := inventory_manifest_held(&inputs.trace, inputs.trace_fd, MEASURE_W_ENTRY.name); err != .None {
		return inventory_issue(err, "Selection_Trace_Stability", MEASURE_W_INDEX)
	}
	return {}
}

@(private)
Measure_Rows :: [12]Row

@(private)
measure_read_rows :: proc(source: []u8, entry: Entry) -> (Measure_Rows, Inventory_Issue) {
	if entry.rows != len(Measure_Rows{}) {
		return {}, inventory_issue(.Membership, "Selection_Row_Count", MEASURE_W_INDEX)
	}
	if err := validate_trace(source, entry, .Directed); err != .None {
		return {}, inventory_issue(err, "Selection_Validate_Trace", MEASURE_W_INDEX)
	}
	return measure_extract_rows(source)
}

// The caller first validates the same bytes. The independent framing below
// borrows spans from them and does not stringify, normalize or copy a row.
@(private)
measure_extract_rows :: proc(source: []u8) -> (rows: Measure_Rows, issue: Inventory_Issue) {
	states, err := measure_find_states(source)
	if err != .None do return {}, inventory_issue(err, "Selection_States", MEASURE_W_INDEX)

	cursor := 0
	if !measure_take(states, &cursor, '[') {
		return {}, inventory_issue(.Invalid, "Selection_States", MEASURE_W_INDEX)
	}
	extracted: Measure_Rows
	for &row, index in extracted {
		if index > 0 && !measure_take(states, &cursor, ',') {
			return {}, inventory_issue(.Membership, "Selection_Row_Count", index)
		}
		measure_skip_space(states, &cursor)
		start := cursor
		if err = measure_span(states, &cursor, '{', 2); err != .None {
			return {}, inventory_issue(err, "Selection_Row_Span", index)
		}
		decoded, decode_error := decode_work(states[start:cursor], u64(index))
		if decode_error != .None do return {}, inventory_issue(decode_error, "Selection_Row_Decode", index)
		if index > 0 {
			if err = check_work_audit_link(extracted[index - 1], decoded); err != .None {
				return {}, inventory_issue(err, "Selection_Row_Audit", index)
			}
		}
		row = decoded
	}
	if !measure_take(states, &cursor, ']') {
		return {}, inventory_issue(.Membership, "Selection_Row_Count", len(extracted))
	}
	measure_skip_space(states, &cursor)
	if cursor != len(states) do return {}, inventory_issue(.Invalid, "Selection_States", MEASURE_W_INDEX)
	return extracted, {}
}

@(private = "file")
Measure_Field :: enum { Meta, Vars, States }

@(private = "file")
measure_find_states :: proc(source: []u8) -> ([]u8, dd.Error) {
	if len(source) > retained_limits(.Directed).trace_bytes do return nil, .Bounds
	cursor := 0
	if !measure_take(source, &cursor, '{') do return nil, .Invalid
	arena: mem.Dynamic_Arena
	backing := context.allocator
	mem.dynamic_arena_init(&arena, backing, backing, block_size = 4096)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	seen: bit_set[Measure_Field]
	states: []u8
	for member in 0 ..< len(Measure_Field) {
		if member > 0 && !measure_take(source, &cursor, ',') do return nil, .Invalid
		measure_skip_space(source, &cursor)
		start := cursor
		if !measure_string_end(source, &cursor) do return nil, .Invalid
		value, fault := q.json_parse(source[start:cursor], allocator)
		if failure, failed := fault.?; failed {
			if failure.kind == .Out_Of_Memory do return nil, .Allocation
			return nil, .Invalid
		}
		key, is_string := value.(string)
		if !is_string || !measure_take(source, &cursor, ':') do return nil, .Invalid

		field: Measure_Field
		opening: u8
		switch key {
		case "#meta": field, opening = .Meta, '{'
		case "vars": field, opening = .Vars, '['
		case "states": field, opening = .States, '['
		case: return nil, .Invalid
		}
		if field in seen do return nil, .Invalid
		seen += {field}
		measure_skip_space(source, &cursor)
		start = cursor
		if err := measure_span(source, &cursor, opening, 1); err != .None do return nil, err
		if field == .States do states = source[start:cursor]
	}
	if !measure_take(source, &cursor, '}') do return nil, .Invalid
	measure_skip_space(source, &cursor)
	if cursor != len(source) || .States not_in seen do return nil, .Invalid
	return states, .None
}

@(private = "file")
measure_skip_space :: proc(source: []u8, cursor: ^int) {
	for cursor^ < len(source) {
		switch source[cursor^] {
		case ' ', '\t', '\r', '\n': cursor^ += 1
		case: return
		}
	}
}

@(private = "file")
measure_take :: proc(source: []u8, cursor: ^int, token: u8) -> bool {
	measure_skip_space(source, cursor)
	if cursor^ == len(source) || source[cursor^] != token do return false
	cursor^ += 1
	return true
}

@(private = "file")
measure_string_end :: proc(source: []u8, cursor: ^int) -> bool {
	if cursor^ == len(source) || source[cursor^] != '"' do return false
	cursor^ += 1
	for cursor^ < len(source) {
		byte := source[cursor^]
		cursor^ += 1
		switch byte {
		case '"': return true
		case '\\':
			if cursor^ == len(source) do return false
			cursor^ += 1
		}
	}
	return false
}

@(private = "file")
measure_span :: proc(source: []u8, cursor: ^int, opening: u8, enclosing: int) -> dd.Error {
	if cursor^ == len(source) || source[cursor^] != opening do return .Invalid
	// The reviewed directed wire permits at most five containers including
	// the root and, for each row, its enclosing states array.
	closers: [5]u8
	depth := enclosing
	for cursor^ < len(source) {
		switch source[cursor^] {
		case '"':
			if !measure_string_end(source, cursor) do return .Invalid
			continue
		case '{', '[':
			if depth == len(closers) do return .Bounds
			closers[depth] = '}' if source[cursor^] == '{' else ']'
			depth += 1
		case '}', ']':
			if source[cursor^] != closers[depth - 1] do return .Invalid
			depth -= 1
		}
		cursor^ += 1
		if depth == enclosing do return .None
	}
	return .Invalid
}
