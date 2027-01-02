package imagenative

import "core:mem"
import "core:slice"
import "core:sys/posix"
import dd "../../desktopdelivery"

@(private)
Held_Metadata_Sibling :: struct {
	name: [256]u8,
	stat: posix.stat_t,
}

@(private)
Held_Metadata_Siblings :: struct {
	legacy: [dynamic]Held_Metadata_Sibling,
	storage: []Held_Metadata_Sibling,
	used: int,
	allocator: mem.Allocator,
}

@(private)
held_metadata_sibling_rows :: proc(rows: ^Held_Metadata_Siblings, $checked: bool) -> []Held_Metadata_Sibling {
	when checked {
		return rows.storage[:rows.used]
	} else {
		return rows.legacy[:]
	}
}

@(private)
held_metadata_free_siblings :: proc(rows: ^Held_Metadata_Siblings, $checked: bool) -> dd.Error {
	when checked {
		err := delete(rows.storage, rows.allocator) if rows.storage != nil else nil
		rows^ = {}
		return .IO if err != nil else .None
	} else {
		delete(rows.legacy)
		rows^ = {}
		return .None
	}
}

@(private = "file")
SIBLING_BLOCK :: 128

@(private = "file")
SIBLING_BYTE_CUT_ROWS :: int(READ_FILE_BYTE_LIMIT) / size_of(Held_Metadata_Sibling)

// A row block uses at most 128 comparisons and 128 moves and fits within
// 1 MiB even when reading two rows and writing one per comparison.
#assert(3 * SIBLING_BLOCK * size_of(Held_Metadata_Sibling) <= 1024 * 1024)

@(private = "file")
held_metadata_copy_siblings :: proc(c: ^Read_Checks, dst, src: []Held_Metadata_Sibling) -> dd.Error {
	until_cut := SIBLING_BYTE_CUT_ROWS
	for at := 0; at < len(src); {
		if !read_file_progress(c, 1, until_cut == 0) do return .Invalid
		if until_cut == 0 do until_cut = SIBLING_BYTE_CUT_ROWS
		count := min(SIBLING_BLOCK, until_cut, len(src) - at)
		end := at + count
		copy(dst[at:end], src[at:end])
		at = end
		until_cut -= count
		if !read_file_progress(c, 0) do return .Invalid
	}
	return .None
}

@(private)
held_metadata_append_sibling :: proc(
	rows: ^Held_Metadata_Siblings, row: Held_Metadata_Sibling, $checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	when checked {
		if rows.used == len(rows.storage) {
			limit := max(int) / size_of(Held_Metadata_Sibling)
			if rows.used >= limit do return {primary = .Allocation}
			capacity := SIBLING_BLOCK
			if rows.used > 0 do capacity = rows.used + min(rows.used, limit - rows.used)
			if !read_file_progress(c, 1) do return {primary = .Invalid}
			next, allocated := non_zero_make([]Held_Metadata_Sibling, capacity, rows.allocator)
			if allocated != nil do return {primary = .Allocation}
			failure: Held_Metadata_Failure
			if !read_file_progress(c, 0) {
				failure.primary = .Invalid
			} else {
				failure.primary = held_metadata_copy_siblings(c, next, rows.storage[:rows.used])
			}
			if failure != {} {
				if delete(next, rows.allocator) != nil do failure.cleanup = .IO
				return failure
			}
			old := rows.storage
			rows.storage = next
			if old != nil && delete(old, rows.allocator) != nil do return {cleanup = .IO}
		}
		if !read_file_progress(c, 1) do return {primary = .Invalid}
		rows.storage[rows.used] = row
		rows.used += 1
		if !read_file_progress(c, 0) do return {primary = .Invalid}
	} else {
		if _, err := append(&rows.legacy, row); err != nil do return {primary = .Allocation}
	}
	return {}
}

@(private = "file")
held_metadata_sibling_less :: proc(a, b: Held_Metadata_Sibling) -> bool {
	for byte, i in a.name {
		if byte != b.name[i] do return byte < b.name[i]
	}
	return false
}

@(private)
held_metadata_sort_siblings :: proc(
	rows: []Held_Metadata_Sibling, allocator: mem.Allocator, $checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	when checked {
		if len(rows) < 2 do return {}
		if !read_file_progress(c, 1) do return {primary = .Invalid}
		workspace, allocated := non_zero_make([]Held_Metadata_Sibling, len(rows), allocator)
		if allocated != nil do return {primary = .Allocation}
		failure: Held_Metadata_Failure
		if !read_file_progress(c, 0) {
			failure.primary = .Invalid
		} else {
			failure.primary = held_metadata_merge_siblings(c, rows, workspace)
		}
		if delete(workspace, allocator) != nil do failure.cleanup = .IO
		return failure
	} else {
		slice.sort_by(rows, held_metadata_sibling_less)
		return {}
	}
}

// Stable merge passes preserve the legacy unsigned, padded-name order.
// A veto terminates the merge before the next block of comparisons or moves.
@(private = "file")
held_metadata_merge_siblings :: proc(c: ^Read_Checks, rows, workspace: []Held_Metadata_Sibling) -> dd.Error {
	src, dst := rows, workspace
	for width := 1; width < len(rows); width += min(width, len(rows) - width) {
		until_cut := SIBLING_BYTE_CUT_ROWS
		for start := 0; start < len(rows); {
			mid := start + min(width, len(rows) - start)
			end := mid + min(width, len(rows) - mid)
			left, right := start, mid
			for out := start; out < end; {
				if !read_file_progress(c, 1, until_cut == 0) do return .Invalid
				if until_cut == 0 do until_cut = SIBLING_BYTE_CUT_ROWS
				count := min(SIBLING_BLOCK, until_cut, end - out)
				for idx in out..<out + count {
					if right < end && (left == mid || held_metadata_sibling_less(src[right], src[left])) {
						dst[idx] = src[right]
						right += 1
					} else {
						dst[idx] = src[left]
						left += 1
					}
				}
				out += count
				until_cut -= count
				if !read_file_progress(c, 0) do return .Invalid
			}
			start = end
		}
		src, dst = dst, src
	}
	if raw_data(src) != raw_data(rows) do return held_metadata_copy_siblings(c, rows, src)
	return .None
}

// Darwin filesystems can count every immediate entry (APFS) or only
// subdirectories. Both endpoints must fit the same convention. Widen the
// reported counts and bound the measured count before adding "." and "..".
@(private)
held_metadata_parent_links :: proc(before, after, entries, directories: u64, kind: Held_Metadata_Kind) -> bool {
	if directories > entries || (kind != .File && kind != .Directory) do return false
	directory_delta: u64 = 1 if kind == .Directory else 0
	limit := u64(max(u16))
	return (entries <= limit - 3 && before == entries + 2 && after == entries + 3) ||
	       (directories <= limit - 2 - directory_delta &&
	        before == directories + 2 && after == directories + 2 + directory_delta)
}

@(private)
held_metadata_sibling_directories :: proc(
	rows: []Held_Metadata_Sibling, $checked: bool, c: ^Read_Checks,
) -> (u64, dd.Error) {
	count: u64
	for start := 0; start < len(rows); {
		if !read_create_progress(checked, c, 1) do return 0, .Invalid
		end := start + min(SIBLING_BLOCK, len(rows) - start)
		for row in rows[start:end] {
			if transmute(u16)row.stat.st_mode & 0o170000 == 0o040000 do count += 1
		}
		start = end
		// The caller classifies the link and parent comparisons before the
		// last return check.
		if start < len(rows) && !read_create_progress(checked, c, 0) do return 0, .Invalid
	}
	return count, .None
}

@(private)
held_metadata_same_siblings :: proc(
	before, after: []Held_Metadata_Sibling, device: u64, $checked: bool, c: ^Read_Checks,
) -> dd.Error {
	if len(before) != len(after) do return .Identity
	for start := 0; start < len(before); {
		if !read_create_progress(checked, c, 1) do return .Invalid
		end := start + min(SIBLING_BLOCK, len(before) - start)
		for i in start..<end {
			row := &before[i]
			if row.name != after[i].name || held_metadata_identity(row.stat).id.device != device ||
			   !held_metadata_stable(row.stat, after[i].stat) ||
			   (i > 0 && row.name == before[i - 1].name) {
				return .Identity
			}
		}
		start = end
		if !read_create_progress(checked, c, 0) do return .Invalid
	}
	return .None
}
