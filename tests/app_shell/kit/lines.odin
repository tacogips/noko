#+build darwin
// The output of the drivers: one JSON object per line, whole through its LF or
// reported as not written, and the faults that show it.
package kit

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

// Takes some of data and says how many bytes. ok false: an error.
Write :: proc(ctx: rawptr, data: []u8) -> (n: int, ok: bool)

// Where lines go. The zero value writes nothing and reports that.
Writer :: struct {
	ctx:   rawptr, // lifetime: owned by the maker of the writer
	write: Write,
}

@(private)
write_stdout :: proc(ctx: rawptr, data: []u8) -> (n: int, ok: bool) {
	for {
		got := posix.write(posix.STDOUT_FILENO, raw_data(data), uint(len(data)))
		if got >= 0 {return int(got), true}
		if posix.errno() != .EINTR {return 0, false}
	}
}

stdout_writer :: proc() -> Writer {
	return {write = write_stdout}
}

// The record and then its LF. It stops at an error or at a call that takes
// nothing, and never writes a byte a second time.
write_record :: proc(w: Writer, data: []u8) -> bool {
	if w.write == nil {return false}
	lf := [1]u8{'\n'}
	for part in ([2][]u8{data, lf[:]}) {
		rest := part
		for len(rest) > 0 {
			n, ok := w.write(w.ctx, rest)
			if !ok || n <= 0 || n > len(rest) {return false}
			rest = rest[n:]
		}
	}
	return true
}

// Writes nothing of a value that cannot be serialized. The bytes stay with a.
emit_to :: proc(value: any, a: mem.Allocator, out: Writer) -> bool {
	data, err := json.marshal(value, {}, a)
	if err != nil {
		fmt.eprintfln("driver: cannot serialize a line: %v", err)
		return false
	}
	if !write_record(out, data) {
		fmt.eprintln("driver: a line was not written")
		return false
	}
	return true
}

emit :: proc(value: any, a: mem.Allocator) -> bool {
	return emit_to(value, a, stdout_writer())
}

// A writer of the controls. `whole` records reach the output. Of the next one it
// takes `prefix` bytes, ALL for all before its LF, and discards them; from then
// on it takes nothing, with an error or, when it stalls, with no progress. No
// call takes more than `step` bytes.
Faulty :: struct {
	whole, prefix, step: int,
	stalls:              bool,
	taken:               int, // of the faulted record
}

// Every record, at most three bytes at a time.
short_writes :: proc() -> Faulty {
	return {whole = ALL, step = 3}
}

// lifetime: f outlives the returned writer.
faulty :: proc(f: ^Faulty) -> Writer {
	return {ctx = f, write = write_faulty}
}

@(private)
write_faulty :: proc(ctx: rawptr, data: []u8) -> (n: int, ok: bool) {
	f := (^Faulty)(ctx)
	n = min(len(data), f.step)
	lf := strings.index_byte(string(data[:n]), '\n')
	if f.whole > 0 {
		if lf >= 0 {n = lf + 1}
		got := write_stdout(nil, data[:n]) or_return
		if got > 0 && data[got - 1] == '\n' {f.whole -= 1}
		return got, true
	}
	if lf >= 0 {n = lf}
	n = min(n, f.prefix - f.taken)
	if n <= 0 {return 0, f.stalls}
	f.taken += n
	return n, true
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

// The memory and output of one step of a driver: what its record is built with,
// what serializes its line and where the line goes.
Memory :: struct {
	build, write: mem.Allocator, // lifetime: borrowed for the step
	out:          Writer,
}

live_memory :: proc() -> Memory {
	return {build = context.temp_allocator, write = context.temp_allocator, out = stdout_writer()}
}

// The line of one step, serialized and written as its memory says.
emit_step :: proc(value: any, m: Memory) -> bool {
	return emit_to(value, m.write, m.out)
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
