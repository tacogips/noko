package catalog

import "core:mem"

// Parsing an inbound worker and classifying ordinary plans both borrow this
// scratch space. Dynamic_Arena may grow its block lists even during destroy.
// Remember failures there before handing a plan or a snapshot to the caller.
@(private)
Definition_Scratch :: struct {
 arena: mem.Dynamic_Arena,
 backing: mem.Allocator,
 failed, closed: bool,
}

@(private = "file")
definition_scratch_alloc :: proc(
 data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
 loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
 s := (^Definition_Scratch)(data)
 a := s.backing
 bytes, err := a.procedure(a.data,mode,size,alignment,old,old_size,loc)
 if err != nil {
  #partial switch mode {
  case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
   s.failed = true
  }
 }
 return bytes, err
}

@(private)
definition_scratch_open :: proc(s: ^Definition_Scratch, a: mem.Allocator) -> mem.Allocator {
 s.backing = a
 tracked := mem.Allocator{definition_scratch_alloc,s}
 mem.dynamic_arena_init(&s.arena,tracked,tracked)
 return mem.dynamic_arena_allocator(&s.arena)
}

@(private)
definition_scratch_close :: proc(s: ^Definition_Scratch) -> bool {
 if !s.closed {
  mem.dynamic_arena_destroy(&s.arena)
  s.closed = true
 }
 return !s.failed
}
