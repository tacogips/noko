package gmail

// The output of a command: a line that is whole or not there. A builder that
// cannot grow drops what it was given and says nothing, so the allocations of
// the line are watched, and it reaches its destination in one piece. The line
// reaches a stream through one checked loop.

import "core:mem"
import "core:strings"

// Write text with the procedures of strings; output_commit tells whether all of
// it is there.
Output :: struct {
	text:    strings.Builder,
	backing: mem.Allocator,
	short:   bool, // an allocation of text failed, so bytes may be missing
}

// o must stay where it is until output_destroy: text allocates through it.
output_init :: proc(o: ^Output, allocator := context.allocator) -> bool {
	o^ = {backing = allocator}
	text, err := strings.builder_make(mem.Allocator{output_allocate, o})
	o.text = text
	return err == nil
}

output_destroy :: proc(o: ^Output) {
	strings.builder_destroy(&o.text)
	o^ = {}
}

@(private)
output_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	o := (^Output)(data)
	bytes, err := o.backing.procedure(o.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		// A mode that is not implemented is tried again another way.
		if err != nil && err != .Mode_Not_Implemented {o.short = true}
	}
	return bytes, err
}

// Appends the parts to b, all of them or nothing.
write_whole :: proc(b: ^strings.Builder, parts: ..string) -> bool {
	before := strings.builder_len(b^)
	for part in parts {
		if strings.write_string(b, part) != len(part) {
			resize(&b.buf, before)
			return false
		}
	}
	return true
}

// Appends the line to dst. False, with dst as before, when any part of it was
// lost here or does not fit there.
output_commit :: proc(o: ^Output, dst: ^strings.Builder) -> bool {
	if o.short {return false}
	return write_whole(dst, strings.to_string(o.text))
}

Write_Result :: enum u8 {
	Wrote,
	Interrupted, // nothing was taken; try again
	Failed,
}

// One end that takes bytes. write may take fewer than it is given.
Sink :: struct {
	write: proc(ctx: rawptr, data: []u8) -> (int, Write_Result),
	ctx:   rawptr,
}

// Writes all of text. False on an error or a write that makes no progress; how
// much arrived is then unknown to the reader, so nothing is written again.
deliver :: proc(sink: Sink, text: string) -> bool {
	rest := transmute([]u8)text
	for len(rest) > 0 {
		n, result := sink.write(sink.ctx, rest)
		switch result {
		case .Interrupted:
			continue
		case .Failed:
			return false
		case .Wrote:
		}
		if n <= 0 || n > len(rest) {return false}
		rest = rest[n:]
	}
	return true
}
