#+test

#+build darwin
package deliverylocal

import "core:compress/deflate"
import "core:hash"
import "core:mem"
import "core:testing"
import dd ".."

@(private = "file")
Progress_Event :: struct {
	units: u64,
	force: bool,
}

@(private = "file")
Progress_Trace :: struct {
	events: [2304]Progress_Event,
	count, deny_at: int,
	deny: dd.Error,
}

@(private = "file")
progress_test_tick :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	trace := cast(^Progress_Trace)data
	if trace.count < len(trace.events) do trace.events[trace.count] = {units, force}
	trace.count += 1
	if trace.count == trace.deny_at do return trace.deny
	return .None
}

@(private = "file")
progress_test_binding :: proc(trace: ^Progress_Trace) -> Read_Progress {
	return {trace, progress_test_tick}
}

// Synthetic ARM64 executable with the required load commands and an inert
// signature range. The tests validate these bytes without executing them.
@(private = "file")
PROGRESS_MACH :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
progress_test_le32 :: proc(out: []u8, word: u32) {
	for i in 0..<4 do out[i] = u8(word >> uint(i*8))
}

@(private = "file")
progress_test_library_image :: proc(t: ^testing.T, out: []u8, name: string, command_size: int) -> []u8 {
	base := PROGRESS_MACH
	bytes := mem.slice_to_bytes(base[:])
	if !testing.expect_value(t, len(bytes), 108) do return nil
	copy(out[:88], bytes[:88])
	copy(out[88+command_size:], bytes[88:])
	progress_test_le32(out[16:], 4)
	progress_test_le32(out[20:], u32(72 + command_size))
	progress_test_le32(out[88:], 0x0c)
	progress_test_le32(out[92:], u32(command_size))
	progress_test_le32(out[96:], 24)
	copy(out[112:], name)
	progress_test_le32(out[96+command_size:], u32(104+command_size))
	return out[:108+command_size]
}

@(test)
read_progress_image_sequence_and_nested_veto :: proc(t: ^testing.T) {
	program := PROGRESS_MACH
	bytes := mem.slice_to_bytes(program[:])
	if !testing.expect_value(t, len(bytes), 108) do return
	trace: Progress_Trace
	ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, ok && err == .None && release_valid_image(bytes))
	expected := [19]u64{
		1, 0, 1, 0, 1, 0, 1, 0, 0, // Packaging header, commands and exit.
		1, 0, 1, 0, 1, 1, 0, 0, 1, 0, // Local header, commands and dyld path.
	}
	if !testing.expect_value(t, trace.count, len(expected)) do return
	for units, i in expected do testing.expect_value(t, trace.events[i], Progress_Event{units, false})
	for units, i in expected {
		trace = {deny_at = i+1, deny = i % 2 == 0 ? .Timeout : .Authority}
		ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
		testing.expect(t, !ok && err == trace.deny)
		testing.expect_value(t, trace.count, i+1)
		testing.expect_value(t, trace.events[i], Progress_Event{units, false})
	}
}

@(test)
read_progress_image_invalid_inputs_and_local_failure :: proc(t: ^testing.T) {
	program := PROGRESS_MACH
	bytes := mem.slice_to_bytes(program[:])
	if !testing.expect_value(t, len(bytes), 108) do return
	trace: Progress_Trace
	for progress in ([?]Read_Progress{{}, {data = &trace}, {tick = progress_test_tick}}) {
		ok, err := release_valid_image_checked(bytes, progress)
		testing.expect(t, !ok && err == .Invalid && trace.count == 0)
	}
	// Late local rejection of dyld padding. Callback 16 would have been
	// the successful return from the path block. It must never run.
	bytes[87] = 'x'
	trace = {deny_at = 16, deny = .Timeout}
	ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, !ok && err == .Image && !release_valid_image(bytes))
	testing.expect_value(t, trace.count, 15)
	bytes[87] = 0

	// An otherwise accepted non-path command is no substitute for dyld.
	// The final command's return tick must see the missing-dyld refusal first.
	bytes[56] = 0x1b
	trace = {deny_at = 17, deny = .Timeout}
	ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, !ok && err == .Image && !release_valid_image(bytes))
	testing.expect_value(t, trace.count, 16)
	bytes[56] = 0x0e

	// The first nested malformed header also has no successful return tick.
	bytes[0] = 0
	trace = {deny_at = 2, deny = .Timeout}
	ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, !ok && err == .Image)
	testing.expect_value(t, trace.count, 1)
	bytes[0] = 0xcf

	for end in 0..=len(bytes) {
		trace = {}
		ok, err = release_valid_image_checked(bytes[:end], progress_test_binding(&trace))
		testing.expect_value(t, ok, end == 108)
		testing.expect_value(t, ok, release_valid_image(bytes[:end]))
		testing.expect_value(t, err, ok ? dd.Error.None : dd.Error.Image)
	}
}

@(test)
read_progress_image_padding_cut :: proc(t: ^testing.T) {
	// Packaging stops reading the library name at NUL. The large padding
	// makes the delivery-local pass cross its own forced byte boundary.
	COMMAND_SIZE :: 16*1024*1024 + 64
	out, allocated := make([]u8, 108+COMMAND_SIZE)
	if !testing.expect(t, allocated == nil) do return
	defer delete(out)
	bytes := progress_test_library_image(t, out, "/usr/lib/x", COMMAND_SIZE)
	if !testing.expect_value(t, len(bytes), 16_777_388) do return
	trace: Progress_Trace
	ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
	if !testing.expect(t, ok && err == .None && release_valid_image(bytes)) do return
	if !testing.expect_value(t, trace.count, 63) do return
	forced := 0
	for event, i in trace.events[:trace.count] {
		if event.force {
			testing.expect_value(t, forced, 0)
			testing.expect_value(t, event.units, 0)
			forced = i+1
		}
	}
	// The path entry follows 24 earlier ticks. Sixteen byte blocks add 32 ticks.
	if !testing.expect_value(t, forced, 56) do return
	for i in forced-32..<forced {
		testing.expect_value(t, trace.events[i].units, i % 2 == (forced-32) % 2 ? u64(1) : u64(0))
	}
	trace = {deny_at = forced, deny = .Cancelled}
	ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, !ok && err == .Cancelled)
	testing.expect_value(t, trace.count, forced)

	// Put a malformed byte immediately beyond the cut. The next entry
	// runs, then the local refusal wins before its return checkpoint.
	bytes[112+16*1024*1024] = 'x'
	trace = {deny_at = forced+2, deny = .Timeout}
	ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
	testing.expect(t, !ok && err == .Image && !release_valid_image(bytes))
	testing.expect_value(t, trace.count, forced+1)
}

@(test)
read_progress_image_component_cut_and_path_parity :: proc(t: ^testing.T) {
	PREFIX :: "/usr/lib"
	PREFIX_COMPONENTS :: 2
	SUFFIX_COMPONENT :: "/x"
	COMPONENT_CUT :: 256
	LAST_COUNT :: COMPONENT_CUT + 1
	out: [1132]u8
	// The longest path is 8 prefix bytes plus 255 two-byte components.
	// The zeroed command body supplies the NUL after these 518 path bytes.
	name: [len(PREFIX) + (LAST_COUNT - PREFIX_COMPONENTS)*len(SUFFIX_COMPONENT)]u8
	copy(name[:len(PREFIX)], PREFIX)
	for at := len(PREFIX); at < len(name); at += len(SUFFIX_COMPONENT) {
		copy(name[at:at+len(SUFFIX_COMPONENT)], SUFFIX_COMPONENT)
	}

	// Packaging counts slash bytes, including the leading slash, and
	// needs another block for the last leaf at 256. Delivery counts
	// actual components and needs its second block at 257.
	Component_Case :: struct {
		components, path_bytes, ticks: int,
	}
	trace: Progress_Trace
	for test in ([?]Component_Case{
		{COMPONENT_CUT - 1, 514, 31},
		{COMPONENT_CUT, 516, 33},
		{LAST_COUNT, 518, 35},
	}) {
		path_end := len(PREFIX) + (test.components - PREFIX_COMPONENTS)*len(SUFFIX_COMPONENT)
		if !testing.expect_value(t, path_end, test.path_bytes) do return
		out = {}
		bytes := progress_test_library_image(t, out[:], string(name[:path_end]), 1024)
		if !testing.expect_value(t, len(bytes), 1132) do return
		testing.expect_value(t, bytes[112+path_end], u8(0))
		trace = {}
		ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
		testing.expect(t, ok && err == .None && release_valid_image(bytes))
		if !testing.expect_value(t, trace.count, test.ticks) do return
		if test.components == LAST_COUNT {
			// Delivery's first component block returns immediately before
			// the second block enters. A veto there prevents its return.
			second_block :: 31
			testing.expect_value(t, trace.events[second_block-2], Progress_Event{0, false})
			testing.expect_value(t, trace.events[second_block-1], Progress_Event{1, false})
			testing.expect_value(t, trace.events[second_block], Progress_Event{0, false})
			trace = {deny_at = second_block, deny = .Timeout}
			ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
			testing.expect(t, !ok && err == .Timeout)
			testing.expect_value(t, trace.count, second_block)
			testing.expect_value(t, trace.events[second_block-1], Progress_Event{1, false})
		}
	}

	Path_Case :: struct {
		path: string,
		valid: bool,
	}
	for test in ([?]Path_Case{
		{"/usr/lib/x", true}, {"/System/Library/A/B", true}, {"/usr/lib//x", false},
		{"/usr/lib/./x", false}, {"/usr/lib/../x", false}, {"/usr/lib/x/", false},
		{"/usr/lib/x y", false}, {"/usr/lib/x\\y", false}, {"/elsewhere/x", false},
	}) {
		out = {}
		bytes := progress_test_library_image(t, out[:], test.path, 1024)
		if !testing.expect_value(t, len(bytes), 1132) do return
		trace = {}
		ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
		testing.expect_value(t, ok, test.valid)
		testing.expect_value(t, ok, release_valid_image(bytes))
		testing.expect_value(t, err, ok ? dd.Error.None : dd.Error.Image)
	}
}

@(test)
read_progress_image_component_byte_cuts :: proc(t: ^testing.T) {
	CUT :: 16*1024*1024
	NAME_OFFSET :: 112
	Byte_Case :: struct {
		path_bytes, ticks, component_entry: int,
		forced: []int,
	}
	// Forced ticks are ordered by pass: packaging name, packaging library,
	// delivery path, and delivery components. Each entry is one-based.
	for test in ([?]Byte_Case{
		{CUT+1, 1121, 605, {39, 555, 602, 1118}},
		{2*CUT+3, 2215, 1183, {39, 71, 587, 1101, 1148, 1180, 1696, 2210}},
	}) {
		command_size := (24 + test.path_bytes + 1 + 7) / 8 * 8
		out, allocated := make([]u8, 108+command_size)
		if !testing.expect(t, allocated == nil) do return
		defer delete(out)
		bytes := progress_test_library_image(t, out, "", command_size)
		if !testing.expect_value(t, len(bytes), 108+command_size) do return
		path := bytes[NAME_OFFSET:][:test.path_bytes]
		for &c in path do c = 'a'
		copy(path, "/usr/lib/")
		// The component pass starts after the leading slash. Account for
		// 8 prefix bytes, 248 bytes in one leaf with its slash, then 256
		// bytes per leaf with its slash. The first cut occurs after 65538
		// leaves, inside a 256-leaf work block.
		for at := 256; at < len(path); at += 256 do path[at] = '/'
		if len(path) == CUT+1 {
			// Finish on the cut with a valid one-byte final leaf.
			path[CUT-1], path[CUT] = '/', 'a'
		} else {
			// Keep the first cut on its slash. The second cut lands one
			// byte into the last leaf, which continues after the callback.
			path[2*CUT-1], path[2*CUT] = '/', 'a'
		}
		testing.expect_value(t, bytes[NAME_OFFSET+len(path)], u8(0))

		// A frozen clock never triggers a time poll. Count every entry
		// across all nested passes to rule out reaching the unit limit.
		trace: Progress_Trace
		ok, err := release_valid_image_checked(bytes, progress_test_binding(&trace))
		if !testing.expect(t, ok && err == .None && release_valid_image(bytes)) do return
		if !testing.expect_value(t, trace.count, test.ticks) do return
		units: u64
		forced := 0
		for event, i in trace.events[:trace.count] {
			units += event.units
			if event.force {
				if !testing.expect(t, forced < len(test.forced)) do return
				testing.expect_value(t, i+1, test.forced[forced])
				testing.expect_value(t, event.units, u64(0))
				forced += 1
			}
		}
		if !testing.expect_value(t, forced, len(test.forced)) do return
		testing.expect(t, units < 4096)
		first_cut := test.component_entry + 2*257 - 1
		last_cut := test.forced[len(test.forced)-1]
		testing.expect_value(t, trace.events[test.component_entry-1], Progress_Event{1, false})
		testing.expect_value(t, trace.events[first_cut-1], Progress_Event{0, true})
		testing.expect_value(t, trace.events[last_cut], Progress_Event{len(path) > CUT+1 ? u64(1) : u64(0), false})

		trace = {deny_at = last_cut, deny = .Authority}
		ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
		testing.expect(t, !ok && err == .Authority)
		testing.expect_value(t, trace.count, last_cut)

		// A dot leaf ending on the first cut must suppress the forced
		// return tick. Packaging accepts dot and the path pass accepts its bytes.
		if len(path) == CUT+1 {
			path[CUT] = '.'
		} else {
			path[CUT-2], path[CUT-1] = '/', '.'
		}
		trace = {deny_at = first_cut, deny = .Timeout}
		ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
		testing.expect(t, !ok && err == .Image && !release_valid_image(bytes))
		testing.expect_value(t, trace.count, first_cut-1)

		if len(path) > CUT+1 {
			path[CUT-2], path[CUT-1] = 'a', 'a'
			path[CUT+1], path[CUT+2] = '.', '/'
			trace = {deny_at = first_cut+2, deny = .Timeout}
			ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
			testing.expect(t, !ok && err == .Image && !release_valid_image(bytes))
			testing.expect_value(t, trace.count, first_cut+1)
			testing.expect_value(t, trace.events[first_cut-1], Progress_Event{0, true})
			trace = {deny_at = first_cut, deny = .Cancelled}
			ok, err = release_valid_image_checked(bytes, progress_test_binding(&trace))
			testing.expect(t, !ok && err == .Cancelled)
			testing.expect_value(t, trace.count, first_cut)
		}
	}
}

@(private = "file")
progress_test_be32 :: proc(out: []u8, word: u32) {
	for i in 0..<4 do out[i] = u8(word >> uint(24-i*8))
}

@(private = "file")
progress_test_chunk :: proc(out: []u8, name: string, body: []u8) -> int {
	progress_test_be32(out, u32(len(body)))
	copy(out[4:], name)
	copy(out[8:], body)
	end := 8+len(body)
	progress_test_be32(out[end:], hash.crc32(out[4:end]))
	return end+4
}

@(private = "file")
progress_test_icon :: proc(out: []u8) -> []u8 {
	at := 8
	sizes := ICON_SIZES
	for tag, i in ICON_TAGS {
		side := sizes[i]
		rows, allocated := make([]u8, int(side*(side+1)))
		if allocated != nil do return nil
		defer delete(rows)
		compressed: [dynamic]u8
		defer delete(compressed)
		if deflate.compress_zlib(&compressed, rows) != nil || len(out)-at < 65+len(compressed) do return nil
		start := at
		copy(out[at:], tag)
		copy(out[at+8:], "\x89PNG\r\n\x1a\n")
		at += 16
		header: [13]u8
		progress_test_be32(header[:], side)
		progress_test_be32(header[4:], side)
		header[8] = 8
		at += progress_test_chunk(out[at:], "IHDR", header[:])
		at += progress_test_chunk(out[at:], "IDAT", compressed[:])
		at += progress_test_chunk(out[at:], "IEND", nil)
		progress_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	progress_test_be32(out[4:], u32(at))
	return out[:at]
}

@(test)
read_progress_icon_decode_and_local_failure :: proc(t: ^testing.T) {
	out: [64*1024]u8
	icon := progress_test_icon(out[:])
	if !testing.expect(t, icon != nil && valid_icon(icon)) do return
	trace: Progress_Trace
	check := read_progress_begin(progress_test_binding(&trace))
	testing.expect(t, valid_icon_impl(icon, &check, true) && check.primary == .None)
	testing.expect_value(t, trace.count, 2+len(ICON_TAGS)*25)

	// Refuse after each owned ImageIO acquisition in the first tag, or
	// after the final size lookup. Each must unwind with no further ticks.
	for stop in ([?]int{8, 10, 16, 24, 26}) {
		trace = {deny_at = stop, deny = .Cancelled}
		check = read_progress_begin(progress_test_binding(&trace))
		testing.expect(t, !valid_icon_impl(icon, &check, true) && check.primary == .Cancelled)
		testing.expect_value(t, trace.count, stop)
		testing.expect_value(t, trace.events[stop-1], Progress_Event{0, false})
	}
	trace = {deny_at = 6, deny = .Timeout}
	check = read_progress_begin(progress_test_binding(&trace))
	icon[16] = 0 // Bad PNG header in the first valid ICNS tag.
	testing.expect(t, !valid_icon_impl(icon, &check, true) && check.primary == .Icon && !valid_icon(icon))
	testing.expect_value(t, trace.count, 5)

	icon[16] = 0x89
	icon = icon[:8+int(be32_at(icon, 12))]
	progress_test_be32(icon[4:], u32(len(icon)))
	trace = {deny_at = 27, deny = .Timeout}
	check = read_progress_begin(progress_test_binding(&trace))
	testing.expect(t, !valid_icon_impl(icon, &check, true) && check.primary == .Icon && !valid_icon(icon))
	testing.expect_value(t, trace.count, 26)
	testing.expect(t, !read_progress_tick(&check, 1))
	testing.expect_value(t, trace.count, 26)
}
