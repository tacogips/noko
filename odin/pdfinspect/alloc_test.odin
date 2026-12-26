#+test
package pdfinspect

// The one test allocator of this package and the allocation sweep over it.

import "core:mem"
import "core:testing"

// Counts every allocating request, fails the chosen one and requires each
// release or resize to name a live pointer with its exact size. A refused
// release is not passed on.
@(private)
Test_Alloc :: struct {
	inner:      mem.Allocator,
	live:       map[rawptr]int, // in `inner`, not counted
	counter:    int,
	fail_at:    int,
	fired:      bool,
	allocs:     int, // fresh allocations made
	bad:        int,
	used, peak: int,
}

@(private)
test_alloc_init :: proc(t: ^Test_Alloc, fail_at := 0) {
	t^ = Test_Alloc{inner = context.allocator, fail_at = fail_at}
	t.live = make(map[rawptr]int, context.allocator)
}

@(private)
test_alloc_destroy :: proc(t: ^Test_Alloc) {
	delete(t.live)
}

// lifetime: the allocator borrows `t`, which outlives every use of it.
@(private)
test_allocator :: proc(t: ^Test_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = test_alloc_proc, data = t}
}

@(private = "file")
test_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	t := (^Test_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		t.counter += 1
		if t.counter == t.fail_at {
			t.fired = true
			return nil, .Out_Of_Memory
		}
		if old_memory != nil {
			held, known := t.live[old_memory]
			if !known || held != old_size {
				t.bad += 1
				return nil, .Invalid_Argument
			}
		}
		out, err := t.inner.procedure(t.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err != nil {
			return out, err
		}
		if old_memory != nil {
			t.used -= old_size
			delete_key(&t.live, old_memory)
		} else if out != nil {
			t.allocs += 1
		}
		if out != nil {
			t.live[raw_data(out)] = size
			t.used += size
			t.peak = max(t.peak, t.used)
		}
		return out, nil
	case .Free:
		if old_memory == nil {
			return nil, nil
		}
		held, known := t.live[old_memory]
		if !known || held != old_size {
			t.bad += 1
			return nil, .Invalid_Argument
		}
		t.used -= held
		delete_key(&t.live, old_memory)
	}
	return t.inner.procedure(t.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
Run_Outcome :: enum u8 {
	Ok,
	No_Memory,
	Other,
}

// One operation that releases everything it took from `a` before it returns.
@(private)
Sweep_Run :: proc(user: rawptr, a: mem.Allocator) -> Run_Outcome

@(private)
Sweep_Result :: struct {
	clean:     int, // requests of the clean run
	unfired:   int, // a planned fault that never happened
	swallowed: int, // success although the fault fired
	wrong:     int, // another failure than No_Memory
	leaked:    int,
	bad:       int,
	control:   bool, // the clean run and the run past the end both succeed
}

// What a run left in its allocator, recorded before anything is reclaimed.
@(private = "file")
observe :: proc(t: ^Test_Alloc, r: ^Sweep_Result) {
	if len(t.live) != 0 {
		r.leaked += 1
	}
	r.bad += t.bad
}

// Counts a clean run, fails each of its requests in turn and finishes with a
// fault one past the end, which must not fire.
@(private)
sweep :: proc(run: Sweep_Run, user: rawptr) -> (r: Sweep_Result) {
	once :: proc(run: Sweep_Run, user: rawptr, fail_at: int, r: ^Sweep_Result) -> (outcome: Run_Outcome, fired: bool, requests: int) {
		t: Test_Alloc
		test_alloc_init(&t, fail_at)
		defer test_alloc_destroy(&t)
		outcome = run(user, test_allocator(&t))
		observe(&t, r)
		return outcome, t.fired, t.counter
	}
	first, _, clean := once(run, user, 0, &r)
	r.clean = clean
	for n in 1 ..= clean {
		outcome, fired, _ := once(run, user, n, &r)
		if !fired {
			r.unfired += 1
		} else if outcome == .Ok {
			r.swallowed += 1
		} else if outcome != .No_Memory {
			r.wrong += 1
		}
	}
	past, fired, _ := once(run, user, clean + 1, &r)
	r.control = first == .Ok && past == .Ok && !fired
	return
}

@(private)
expect_swept :: proc(t: ^testing.T, r: Sweep_Result, loc := #caller_location) {
	testing.expect(t, r.clean > 0, "the operation allocates", loc = loc)
	testing.expect(t, r.control, "the clean runs succeed", loc = loc)
	testing.expect_value(t, r.unfired, 0, loc = loc)
	testing.expect_value(t, r.swallowed, 0, loc = loc)
	testing.expect_value(t, r.wrong, 0, loc = loc)
	testing.expect_value(t, r.leaked, 0, loc = loc)
	testing.expect_value(t, r.bad, 0, loc = loc)
}

// The sweep itself must reject an operation that ignores a failed allocation
// and succeeds, and its observation one that releases with the wrong size.
@(test)
test_sweep_rejects_a_swallowed_fault :: proc(t: ^testing.T) {
	swallow :: proc(user: rawptr, a: mem.Allocator) -> Run_Outcome {
		p, err := make([]u8, 4, a)
		if err == nil {
			delete(p, a)
		}
		return .Ok
	}
	r := sweep(swallow, nil)
	testing.expect_value(t, r.clean, 1)
	testing.expect_value(t, r.swallowed, 1)

	// The short release stays outside `sweep`: the refused block is still
	// allocated, and only its full slice can give it back.
	short: Test_Alloc
	test_alloc_init(&short)
	defer test_alloc_destroy(&short)
	a := test_allocator(&short)
	p, err := make([]u8, 4, a)
	if !testing.expect_value(t, err, nil) {
		return
	}
	testing.expect_value(t, delete(p[:2], a), mem.Allocator_Error.Invalid_Argument)
	seen: Sweep_Result
	observe(&short, &seen)
	testing.expect_value(t, seen.bad, 1)
	testing.expect_value(t, seen.leaked, 1)
	testing.expect_value(t, len(short.live), 1)
	testing.expect_value(t, short.used, 4)
	testing.expect_value(t, delete(p, a), nil)
	testing.expect_value(t, len(short.live), 0)
	testing.expect_value(t, short.used, 0)
	testing.expect_value(t, short.bad, 1)
}
