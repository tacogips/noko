#+build darwin
package deliverylocal

import "core:mem"
import "core:strings"
import "core:sys/posix"
import dd ".."

@(private)
READ_IO_NAME_ROWS :: 256

@(private)
free_names_impl :: proc(names: ^[dynamic]string, io: ^Read_IO_Check, $checked: bool) {
	for name in names^ {
		read_io_cleanup(io, checked, read_io_free_error(delete(name, names.allocator)))
	}
	read_io_cleanup(io, checked, read_io_free_error(delete(names^)))
	names^ = {}
}

@(private = "file")
read_io_grow_names :: proc(names: ^[dynamic]string, limit: int, io: ^Read_IO_Check) -> bool {
	if len(names^) < cap(names^) do return true
	if !read_io_tick(io, true, 1) do return false
	// The caller established len < limit and verified the allocation bound.
	count := len(names^)
	capacity := max(min(16, limit), count + min(count, limit - count))
	next, allocation := non_zero_make([dynamic]string, count, capacity, names.allocator)
	if allocation != nil {
		read_io_primary(io, true, .Allocation)
		return false
	}
	copied := read_io_tick(io, true, 0)
	for at := 0; copied && at < count; {
		if !read_io_tick(io, true, 1) {
			copied = false
			break
		}
		end := at + min(READ_IO_NAME_ROWS, count - at)
		copy(next[at:end], names^[at:end])
		at = end
		copied = read_io_tick(io, true, 0)
	}
	// Until the entire copy is admitted, the original vector owns the
	// strings. The abandoned vector only owns its backing allocation.
	if !copied {
		read_io_cleanup(io, true, read_io_free_error(delete(next)))
		return false
	}
	old := names^
	names^ = next
	next = {}
	read_io_cleanup(io, true, read_io_free_error(delete(old)))
	return read_io_ready(io, true)
}

// In-place heapsort using the same string ordering as slice.sort. Each sift
// step is bounded and swaps preserve one owner per string even on a veto.
@(private = "file")
read_io_sift_names :: proc(names: []string, start: int, io: ^Read_IO_Check) -> bool {
	root := start
	for root < len(names) / 2 {
		if !read_io_tick(io, true, 1) do return false
		child := root * 2 + 1
		if child + 1 < len(names) && names[child] < names[child+1] do child += 1
		if names[root] >= names[child] do return read_io_tick(io, true, 0)
		names[root], names[child] = names[child], names[root]
		root = child
		if !read_io_tick(io, true, 0) do return false
	}
	return true
}

@(private)
read_io_sort_names :: proc(names: []string, io: ^Read_IO_Check) -> bool {
	for start := len(names) / 2; start > 0; {
		start -= 1
		if !read_io_sift_names(names, start, io) do return false
	}
	for end := len(names) - 1; end > 0; end -= 1 {
		if !read_io_tick(io, true, 1) do return false
		names[0], names[end] = names[end], names[0]
		if !read_io_tick(io, true, 0) || !read_io_sift_names(names[:end], 0, io) do return false
	}
	return true
}

@(private)
read_io_collect_names :: proc(stream: posix.DIR, names: ^[dynamic]string, limit: int, allocator: mem.Allocator,
                              io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	for {
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item == nil {
			if posix.errno() != .NONE do return read_io_primary(io, checked, .IO)
			read_io_tick(io, checked, 0)
			return read_io_primary(io, checked)
		}
		end := int(item.d_namelen)
		if end <= 0 || end >= len(item.d_name) ||
			int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + end ||
			item.d_name[end] != 0 {
			return read_io_primary(io, checked, .Membership)
		}
		name := string(item.d_name[:end])
		if name == "." || name == ".." {
			if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
			continue
		}
		if len(names^) == limit || !valid_leaf(name) do return read_io_primary(io, checked, .Membership)
		when checked do name_buffer: [255]u8
		when checked {
			copy(name_buffer[:end], name)
			name = string(name_buffer[:end])
			if !read_io_tick(io, checked, 0) ||
			   !read_io_grow_names(names, limit, io) ||
			   !read_io_tick(io, checked, 1) {
				return read_io_primary(io, checked)
			}
		}
		kept, allocation := strings.clone(name, allocator)
		if allocation != nil do return read_io_primary(io, checked, .Allocation)
		if _, append_error := append(names, kept); append_error != nil {
			err := read_io_primary(io, checked, .Allocation)
			read_io_cleanup(io, checked, read_io_free_error(delete(kept, allocator)))
			return err
		}
		if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	}
}

@(private)
list_names_checked :: proc(dir: posix.FD, limit: int, allocator: mem.Allocator,
                           io: ^Read_IO_Check) -> ([dynamic]string, Read_IO_Failure) {
	names, _ := list_names_impl(dir, limit, allocator, io, true)
	return names, read_io_failure(io)
}

@(private)
exact_names_checked :: proc(dir: posix.FD, expected: []string, io: ^Read_IO_Check) -> Read_IO_Failure {
	exact_names_impl(dir, expected, io, true)
	return read_io_failure(io)
}

// The checked caller can release an owned listing after any failure.
@(private)
free_names_checked :: proc(names: ^[dynamic]string, io: ^Read_IO_Check) -> Read_IO_Failure {
	if names == nil {
		read_io_primary(io, true, .Invalid)
	} else {
		free_names_impl(names, io, true)
	}
	return read_io_failure(io)
}
