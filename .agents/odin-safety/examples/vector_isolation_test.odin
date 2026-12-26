#+test
package odin_safety_examples

// Vector generation keeps its sampling policy in the generation: a Core run returns the same bytes
// while an Advanced run of either backend is in the middle of its own vectors, and the other way
// round. Each generation is parked at a backing allocation inside its vector loop, so the overlap is
// arranged by events and not by timing.

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import ir "../../../ir"

@(private = "file")
Parking :: struct {
	requests: int,
	park_at:  int, // zero never parks
	parked:   sync.Sema,
	resume:   sync.Sema,
}

@(private = "file")
parking_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	p := (^Parking)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		p.requests += 1
		if p.requests == p.park_at {
			sync.sema_post(&p.parked)
			sync.sema_wait(&p.resume)
		}
	}
	heap := runtime.heap_allocator()
	return heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Job :: struct {
	module: ^ir.Module, // owned by the test, one for each job
	quint:  bool,
	park:   Parking,
	text:   string, // allocated on the heap, released by the test
	ok:     bool,
}

@(private = "file")
VECTORS :: 300

@(private = "file")
generate :: proc(job: ^Job) {
	a := runtime.Allocator{parking_proc, &job.park}
	if job.quint {
		job.text, job.ok = ir.quint_vectors(job.module, "t", 7, VECTORS, a)
	} else {
		job.text, job.ok = ir.lean_vectors(job.module, "T", "T.Extract", 7, VECTORS, a)
	}
	// A generation that ends before its park point must not leave the test waiting.
	sync.sema_post(&job.park.parked)
}

@(private = "file")
SRC_CORE :: "package t\nf :: proc(a: u32, b: u32) -> u32 {\n\treturn a + b\n}\n"

@(private = "file")
SRC_ADVANCED :: "package t\ng :: proc(xs: [4]u32, i: u32) -> u32 {\n\treturn xs[i % 4]\n}\nf :: proc(a: u32, b: u32) -> u32 {\n\treturn a + b\n}\n"

// The control of one job: its own serial run, which also tells how many backing requests it makes.
@(private = "file")
serial :: proc(t: ^testing.T, job: ^Job) -> bool {
	generate(job)
	return testing.expect(t, job.ok && len(job.text) > 8192 && job.park.requests > 4)
}

@(test)
ir_overlapped_vector_generations_keep_their_own_sampling :: proc(t: ^testing.T) {
	core := ir.load_source("t.odin", SRC_CORE, ir.Options{fragment = .Core})
	defer ir.destroy_module(core)
	advanced := ir.load_source("t.odin", SRC_ADVANCED, ir.Options{fragment = .Advanced})
	defer ir.destroy_module(advanced)
	if !testing.expect(t, ir.module_ok(core) && ir.module_ok(advanced)) {return}

	for core_quint in ([2]bool{false, true}) {
		for advanced_quint in ([2]bool{false, true}) {
			control: [2]Job = {{module = core, quint = core_quint}, {module = advanced, quint = advanced_quint}}
			defer for j in control {delete(j.text, runtime.heap_allocator())}
			if !serial(t, &control[0]) || !serial(t, &control[1]) {return}

			live: [2]Job = {{module = core, quint = core_quint}, {module = advanced, quint = advanced_quint}}
			defer for j in live {delete(j.text, runtime.heap_allocator())}
			// Halfway through the requests of the serial run is inside the vector loop.
			for &j, i in live {
				j.park.park_at = control[i].park.requests / 2
			}
			// lifetime: `live` belongs to this iteration; both threads are joined below before it ends.
			first := thread.create_and_start_with_poly_data(&live[0], generate)
			if !testing.expect(t, first != nil) {return}
			sync.sema_wait(&live[0].park.parked) // Core is inside its vectors
			// lifetime: the same `live`, joined by thread.destroy below.
			second := thread.create_and_start_with_poly_data(&live[1], generate)
			if second != nil {
				sync.sema_wait(&live[1].park.parked) // Advanced is inside its vectors
			}
			sync.sema_post(&live[0].park.resume) // Core continues while Advanced is under way
			thread.destroy(first)
			if !testing.expect(t, second != nil) {return}
			sync.sema_post(&live[1].park.resume)
			thread.destroy(second)

			for j, i in live {
				testing.expectf(t, j.ok && j.text == control[i].text, "core quint %v, advanced quint %v: job %d differs, %d bytes, want %d",
					core_quint, advanced_quint, i, len(j.text), len(control[i].text))
			}
		}
	}
}
