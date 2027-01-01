package wrike_variable_contract

import "core:encoding/json"
import "core:io"
import "core:mem"
import "core:strings"
import "core:testing"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"

split_escape_prefix :: `"\u2028\`

Storage_Event :: struct {
	mode: mem.Allocator_Mode,
	owner, old_size, size: int,
}

Storage_Trace :: struct {
	events: [64]Storage_Event,
	count, owners: int,
	refused, overflow: bool,
	free_count, freed_owner, freed_size: int,
}

Storage_Fault :: struct {
	backing: mem.Allocator,
	fail_at: int,
	second_failure: Maybe(int),
	trace: Storage_Trace,
	// Only the callback uses these addresses, while the arena is alive.
	current: [5]rawptr,
	expected_free_prefix: string,
	free_prefix_matches: bool,
}

storage_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                          old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := (^Storage_Fault)(data)
	trace := &fault.trace
	owner := -1
	if old != nil {
		for pointer, i in fault.current {
			if pointer == old {
				owner = i
				break
			}
		}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if old == nil {
			owner = trace.owners
			trace.owners += 1
		}
		at := trace.count
		if at == len(trace.events) || owner < 0 || owner >= len(fault.current) {
			trace.overflow = true
			return nil, .Out_Of_Memory
		}
		trace.events[at] = {mode, owner, old_size, size}
		trace.count += 1
		second, paired := fault.second_failure.?
		if at == fault.fail_at || (paired && at == second) {
			trace.refused = true
			return nil, .Out_Of_Memory
		}
		bytes, err := fault.backing.procedure(fault.backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil do fault.current[owner] = raw_data(bytes)
		return bytes, err
	case .Free:
		trace.free_count += 1
		trace.freed_owner, trace.freed_size = owner, old_size
		if owner >= 0 do fault.current[owner] = nil
		if old != nil && fault.expected_free_prefix != "" && old_size == len(fault.expected_free_prefix) {
			fault.free_prefix_matches = string(mem.byte_slice(old, old_size)) == fault.expected_free_prefix
		}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old, old_size, loc)
}

Storage_Case :: struct {
	label: string,
	request: req.Request,
	fields, literal: string,
	// In first-allocation order: document, wire buffer, ID, number or
	// destination, and cursor. The scalar cutoffs precede the failed field.
	prefix_lengths: [5]int,
	owner_count: int,
	number_owner: int,
	escape_probe: string, // Expected full old buffer at the split inside the second escape.
}

storage_attempt :: proc(t: ^testing.T, row: Storage_Case, fail_at: int, event: Storage_Event, second_failure: Maybe(int) = nil) -> Storage_Trace {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer {
		mem.dynamic_arena_destroy(&arena)
		testing.expectf(t, len(tracking.allocation_map) == 0, "%s event %d: arena retained backing", row.label, fail_at)
	}

	fault := Storage_Fault{backing = mem.dynamic_arena_allocator(&arena), fail_at = fail_at, second_failure = second_failure}
	if event.owner == row.owner_count - 1 && event.old_size == len(row.escape_probe) {
		fault.expected_free_prefix = row.escape_probe
	}
	document, variables, built := reader.direct(row.request, row.fields, {storage_allocator, &fault})
	if fail_at < 0 {
		testing.expectf(t, built && document != "" && variables == row.literal, "%s: successful image differs", row.label)
	} else {
		testing.expectf(t, !built && fault.trace.refused, "%s event %d (%v): expected refusal", row.label, fail_at, event)
		if event.owner == 0 || event.owner == row.number_owner {
			testing.expectf(t, document == "" && variables == "", "%s event %d: expected immediate empty pair", row.label, fail_at)
		} else {
			// Observe borrowed bytes before arena teardown. They are never
			// passed to validation or used as a successful image.
			end := row.prefix_lengths[event.owner]
			if event.owner == 1 do end = event.old_size
			testing.expectf(t, document != "" && 0 <= end && end <= len(row.literal) &&
				variables == row.literal[:end], "%s event %d (%v): got %d prefix bytes, want %d",
				row.label, fail_at, event, len(variables), end)
		}
	}
	if fault.expected_free_prefix != "" {
		testing.expectf(t, fault.free_prefix_matches, "%s event %d: expected retained bytes inside the escape", row.label, fail_at)
	}
	return fault.trace
}

expect_storage_failure :: proc(t: ^testing.T, row: Storage_Case, baseline: ^Storage_Trace, at: int) {
	event := baseline.events[at]
	hit := storage_attempt(t, row, at, event)
	if !testing.expectf(t, !hit.overflow && hit.count > at,
		"%s event %d: trace must reach the failed acquisition", row.label, at) {
		return
	}
	for i in 0..=at {
		if !testing.expectf(t, hit.events[i] == baseline.events[i],
			"%s event %d: event %d changed before or at the fault", row.label, at, i) {
			return
		}
	}

	next := at + 1
	if event.owner != 0 && event.owner != row.number_owner {
		for later in baseline.events[next:baseline.count] {
			// The failed scalar stops immediately and outer puts are sticky.
			// Subsequent scalar calls still acquire and grow their own storage.
			if later.owner == 1 || later.owner == event.owner do continue
			if !testing.expectf(t, next < hit.count && hit.events[next] == later,
				"%s event %d: missing or changed later scalar event %v", row.label, at, later) {
				return
			}
			next += 1
		}
	}
	testing.expectf(t, next == hit.count, "%s event %d: unexpected continued allocation", row.label, at)
	if event.owner >= 2 && event.old_size != 0 {
		testing.expectf(t, hit.free_count == 1 && hit.freed_owner == event.owner && hit.freed_size == event.old_size,
			"%s event %d: failed marshal must attempt to delete the full-capacity builder", row.label, at)
	} else {
		testing.expectf(t, hit.free_count == 0, "%s event %d: unexpected individual free", row.label, at)
	}
}

storage_join :: proc(t: ^testing.T, allocator: mem.Allocator, pieces: ..string) -> string {
	value, err := strings.concatenate(pieces, allocator)
	if !testing.expect(t, err == nil) do return ""
	return value
}

storage_repeat :: proc(t: ^testing.T, allocator: mem.Allocator, piece: string, times: int) -> string {
	value, err := strings.repeat(piece, times, allocator)
	if !testing.expect(t, err == nil) do return ""
	return value
}

storage_task_case :: proc(t: ^testing.T, allocator: mem.Allocator, id, cursor, escaped, label: string) -> Storage_Case {
	view := saved(.Tasks_List, {.Tenant, id}, {.Cursor, cursor}, {.Page_Size, "1000"})
	request, fields, formed := saved_request(t, view, {op = .Tasks_List, target = {.Account, id}, page_size = 1000, cursor = cursor})
	if !formed do return {}
	before_id :: `{"scope":{`
	before_cursor := storage_join(t, allocator, before_id, `"accountId":"`, id, `"},"page":{"pageSize":1000`)
	full := storage_join(t, allocator, before_cursor, `,"nextPageToken":"`, escaped, `"}}`)
	return {label, request, fields, full, {0, 0, len(before_id), 0, len(before_cursor)}, 5, 3, ""}
}

@(test)
long_saved_storage_failures :: proc(t: ^testing.T) {
	fixtures: mem.Dynamic_Arena
	mem.dynamic_arena_init(&fixtures)
	defer mem.dynamic_arena_destroy(&fixtures)
	a := mem.dynamic_arena_allocator(&fixtures)
	id := storage_repeat(t, a, "X", 512)
	repeated := storage_task_case(t, a, id, id, id, "identical ID and cursor")
	input :: "\xe2\x80\xa8\xf4\x8f\xbf\xbf" + "\"\\"
	escape :: `\u2028\udbff\udfff\"\\`
	cursor := storage_repeat(t, a, input, 400)
	quoted_cursor := storage_repeat(t, a, escape, 400)
	escaped := storage_task_case(t, a, id, cursor, quoted_cursor, "long escaped cursor")
	escaped.escape_probe = split_escape_prefix

	component := storage_repeat(t, a, input, 25)
	path := storage_repeat(t, a, storage_join(t, a, "/", component), 3)
	quoted_component := storage_repeat(t, a, escape, 25)
	quoted_path := storage_repeat(t, a, storage_join(t, a, "/", quoted_component), 3)
	view := download_view(path, path)
	set_operand(&view, .ID, id)
	request, fields, formed := saved_request(t, view,
		{op = .Attachments_Download, target = {.Attachment, id}, destination = path})
	if !formed do return
	before_destination := storage_join(t, a, `{"id":"`, id, `"`)
	download := Storage_Case{"long escaped destination", request, fields,
		storage_join(t, a, before_destination, `,"destination":"`, quoted_path, `"}`),
		{0, 0, 1, len(before_destination), 0}, 4, -1, ""}

	for row in ([?]Storage_Case{repeated, escaped, download}) {
		if row.label == "" do return
		baseline := storage_attempt(t, row, -1, {})
		if !testing.expectf(t, !baseline.overflow && baseline.owners == row.owner_count && baseline.free_count == 0,
			"%s: expected a separate successful acquisition for each owner", row.label) {
			continue
		}
		resizes: [5]int
		split_hit := false
		for event, at in baseline.events[:baseline.count] {
			if event.old_size > 0 {
				testing.expectf(t, event.mode == .Resize || event.mode == .Resize_Non_Zeroed,
					"%s event %d: expected resize with existing storage", row.label, at)
				resizes[event.owner] += 1
			} else {
				testing.expectf(t, event.mode == .Alloc || event.mode == .Alloc_Non_Zeroed,
					"%s event %d: expected first allocation", row.label, at)
			}
			if event.owner == row.owner_count - 1 && event.old_size == len(row.escape_probe) && row.escape_probe != "" {
				split_hit = true
			}
			expect_storage_failure(t, row, &baseline, at)
			if row.label == repeated.label && event.owner == 2 && event.old_size == 0 {
				// After the ID fails, sticky outer writes do not acquire
				// storage. The next allocation is the integer's first
				// write. Failing it takes the empty-pair return and prevents
				// the identical cursor from being marshaled.
				number := Storage_Event{owner = row.number_owner}
				hit := storage_attempt(t, row, at, number, at+1)
				testing.expectf(t, !hit.overflow && hit.count == at+2 &&
					hit.events[at] == event && hit.events[at+1].owner == row.number_owner,
					"%s: expected ID failure followed by immediate integer failure", row.label)
			}
		}
		if row.escape_probe != "" do testing.expect(t, split_hit)
		last := row.owner_count - 1
		testing.expectf(t, resizes[1] > 0 && resizes[2] > 1 && resizes[last] > 1,
			"%s: expected repeated scalar growth and outer buffer growth", row.label)
		if row.label == repeated.label do testing.expect_value(t, resizes[2], resizes[4])
	}
}

@(test)
scalar_partial_escape_short_write :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	backing := mem.dynamic_arena_allocator(&arena)
	input :: "\xe2\x80\xa8\xe2\x80\xa8"
	literal :: `"\u2028\u2028"`
	partial :: split_escape_prefix // Capacity 8 holds only the backslash of the second escape.
	for stage in 0..=3 {
		fault := Storage_Fault{backing = backing, fail_at = 1, expected_free_prefix = partial}
		allocator := mem.Allocator{storage_allocator, &fault}
		if stage == 3 {
			encoded, err := json.marshal(input, {}, allocator)
			testing.expect(t, encoded == nil && err == mem.Allocator_Error.Out_Of_Memory)
			testing.expect(t, fault.trace.free_count == 1 && fault.trace.freed_size == len(partial) &&
				fault.free_prefix_matches)
		} else {
			builder, alloc_error := strings.builder_make(0, len(partial), allocator)
			if !testing.expect(t, alloc_error == nil) do return
			defer strings.builder_destroy(&builder)
			switch stage {
			case 0:
				writer := strings.to_writer(&builder)
				n, err := io.write_string(writer, literal[:len(partial)-1])
				if !testing.expect(t, n == len(partial)-1 && err == nil) do return
				n, err = io.write_string(writer, `\u`)
				testing.expect(t, n == 1 && err == .Short_Write)
			case 1:
				err := json.marshal_to_writer(strings.to_writer(&builder), input)
				testing.expect(t, err == io.Error.Short_Write)
			case 2:
				err := json.marshal_to_builder(&builder, input)
				testing.expect(t, err == mem.Allocator_Error.Out_Of_Memory)
			}
			testing.expect_value(t, string(builder.buf[:]), partial)
		}
		testing.expectf(t, !fault.trace.overflow && fault.trace.refused && fault.trace.count == 2 &&
			fault.trace.events[0].size == len(partial) && fault.trace.events[0].old_size == 0 &&
			fault.trace.events[1].old_size == len(partial),
			"stage %d: expected first storage followed by one failed resize and no later write growth", stage)
	}
}
