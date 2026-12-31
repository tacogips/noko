package main

import "core:fmt"
import "core:mem"
import "core:os"
import image "../../../odin/desktopimage"
import q "../../../vendor/raven/quint-odin"

MAX_TRACE_BYTES :: 4 * 1024 * 1024
MAX_TRACE_ROWS :: 81 // init plus up to 80 simulation steps; all directed traces fit.

read_held :: proc(file: ^os.File, size: int, a: mem.Allocator) -> ([]u8, bool) {
	data, alloc_err := make([]u8, size + 1, a)
	if alloc_err != nil do return nil, false
	at := 0
	for at < len(data) {
		n, read_err := os.read(file, data[at:])
		at += n
		if read_err == .EOF do break
		if read_err != nil || n <= 0 do return nil, false
	}
	if at != size do return nil, false
	// The caller owns the arena, including the full backing allocation.
	return data[:size], true
}

run_trace :: proc(path: string, row_count: int) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	named, name_err := os.lstat(path, a)
	if name_err != nil || named.type != .Regular {
		fmt.eprintfln("%q: expected a regular trace", path)
		return 2
	}
	file, open_err := os.open(path, {.Read, .Non_Blocking})
	if open_err != nil {
		fmt.eprintfln("%q: open: %v", path, open_err)
		return 2
	}
	held, stat_err := os.fstat(file, a)
	source: []u8
	read_ok := false
	if stat_err == nil && held.type == .Regular && held.inode == named.inode &&
	   held.device == named.device && 0 < held.size && held.size <= MAX_TRACE_BYTES {
		source, read_ok = read_held(file, int(held.size), a)
	}
	close_err := os.close(file)
	if !read_ok || close_err != nil {
		fmt.eprintfln("%q: failed to read or close bounded regular trace", path)
		return 2
	}
	root, parse_err := q.json_parse(source, a)
	if parse_err != nil {
		fmt.eprintfln("%q: %s", path, q.error_string(parse_err))
		return 2
	}
	return replay(root, row_count, path)
}

replay :: proc(root: q.Json_Value, row_count: int, path: string) -> int {
	rows, trace_err := decode_trace(root, row_count)
	if trace_err != nil {
		fmt.eprintfln("%q: %s", path, q.error_string(trace_err))
		return 2
	}

	machine := image.init()
	for wire, i in rows {
		expected, row_err := decode_row(wire, i)
		if row_err != nil {
			fmt.eprintfln("%q row %d: %s", path, i, q.error_string(row_err))
			return 2
		}
		if i != 0 && !image.step(&machine, expected.op, expected.input) {
			fmt.eprintfln("%q row %d: invalid operation or operands", path, i)
			return 2
		}
		actual := image.snapshot(machine)
		if expected != actual {
			fmt.eprintfln("%q row %d: divergence at %s\nexpected %v\nactual   %v",
				path, i, first_difference(expected, actual), expected, actual)
			return 1
		}
	}
	return 0
}

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 || len(args) % 2 != 0 {
		fmt.eprintln("usage: desktop-image-replay ROWS TRACE [ROWS TRACE ...]")
		os.exit(2)
	}
	total := 0
	for i := 0; i < len(args); i += 2 {
		rows, ok := natural(args[i], MAX_TRACE_ROWS)
		if !ok || rows == 0 || rows > max(int) - total {
			fmt.eprintfln("%q: invalid expected row count", args[i+1])
			os.exit(2)
		}
		if code := run_trace(args[i+1], rows); code != 0 do os.exit(code)
		total += rows
	}
	fmt.printfln("Replayed %d traces and %d rows", len(args) / 2, total)
}
