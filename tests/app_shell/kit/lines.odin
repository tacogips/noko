#+build darwin
// The output of the drivers: one JSON object per line, never a part of one, and
// the allocator that shows it.
package kit

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"

// Writes the line only when all of it could be made. The bytes stay with a.
emit :: proc(value: any, a: mem.Allocator) -> bool {
	data, err := json.marshal(value, {}, a)
	if err != nil {
		fmt.eprintfln("driver: cannot write a line: %v", err)
		return false
	}
	fmt.println(string(data))
	return true
}

// Grants `left` requests for memory and refuses every later one.
Refusing :: struct {
	left:    int,
	backing: mem.Allocator, // lifetime: outlives every use of the refuser
}

// lifetime: r outlives the returned allocator.
refusing :: proc(r: ^Refusing) -> mem.Allocator {
	return {procedure = refusing_proc, data = r}
}

@(private)
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			if r.left <= 0 {return nil, .Out_Of_Memory}
			r.left -= 1
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The memory of one step of a driver: what its record is built with and what
// serializes its line.
Memory :: struct {
	build, write: mem.Allocator, // lifetime: borrowed for the step
}

live_memory :: proc() -> Memory {
	return {context.temp_allocator, context.temp_allocator}
}

// No refusal in a part of Short.
ALL :: max(int)

Short :: struct {
	build, write: Refusing,
}

// The memory of a step with `build` requests granted to the record and `write`
// to its serialization. A part with ALL is the temporary allocator itself, so
// that what marshal returns stays until it is printed.
// lifetime: s outlives the returned memory.
short_memory :: proc(s: ^Short, build, write: int) -> Memory {
	m := live_memory()
	if build != ALL {
		s.build = {left = build, backing = context.temp_allocator}
		m.build = refusing(&s.build)
	}
	if write != ALL {
		s.write = {left = write, backing = context.temp_allocator}
		m.write = refusing(&s.write)
	}
	return m
}

// More than the requests of any record built here.
MOST_REQUESTS :: 256

// Runs build with 0, 1, 2 ... requests granted until it succeeds, and returns
// how many runs were refused. build borrows what it makes from a, which is the
// temporary allocator behind the refuser.
refusals :: proc(ctx: rawptr, build: proc(ctx: rawptr, a: mem.Allocator) -> bool) -> (count: int, ok: bool) {
	for left in 0 ..< MOST_REQUESTS {
		r := Refusing{left = left, backing = context.temp_allocator}
		if build(ctx, refusing(&r)) {return left, true}
	}
	return 0, false
}
