#+build darwin
package main

// The allocator of `noko task`. Release builds use the heap. The fixture driver
// built with -define:RUNHOST_DRIVER=true counts allocations, fails the one named
// by RH_TASK_ALLOC and reports memory that was never released.

import "base:runtime"
import "core:mem"
import "core:os"
import pdfcli "../../pdfcli"

TASK_DRIVER :: #config(RUNHOST_DRIVER, false)

@(private = "file")
Task_Alloc :: struct {
	limit, made, live: int,
}

@(private = "file")
task_alloc_state: Task_Alloc

@(private = "file")
task_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Task_Alloc)(data)
	heap := runtime.heap_allocator()
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		s.made += 1
		if s.made == s.limit {return nil, .Out_Of_Memory}
	}
	out, err := heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, location)
	if allocating && err == nil && len(out) > 0 {s.live += 1}
	if mode == .Free && old_memory != nil {s.live -= 1}
	return out, err
}

task_allocator :: proc() -> mem.Allocator {
	when TASK_DRIVER {
		want := os.get_env_alloc("RH_TASK_ALLOC", context.temp_allocator)
		for c in transmute([]u8)want {task_alloc_state.limit = task_alloc_state.limit * 10 + int(c - '0')}
		return {task_alloc_proc, &task_alloc_state}
	} else {
		_ = os.get_env_alloc
		_ = task_alloc_proc
		return runtime.heap_allocator()
	}
}

task_allocator_report :: proc() {
	when TASK_DRIVER {
		if task_alloc_state.live != 0 {_ = pdfcli.write_all(.Err, "noko task: allocation imbalance\n")}
	} else {
		_ = pdfcli.write_all
	}
}
