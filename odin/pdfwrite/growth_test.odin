#+test
package pdfwrite

import "core:mem"
import "core:strings"
import "core:testing"

// Moves every resized block, as an allocator that cannot extend in place does.
// Counts the requests and the bytes moved, fails the chosen request and refuses
// a release with the wrong size.
@(private = "file")
Mover :: struct {
	inner:                                 mem.Allocator,
	live:                                  map[rawptr]int, // in `inner`
	requests, copied, fail_at, bad:        int,
}

@(private = "file")
mover_proc :: proc(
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
	m := (^Mover)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free:
		if old_memory != nil {
			held, known := m.live[old_memory]
			if !known || held != old_size {
				m.bad += 1
				return nil, .Invalid_Argument
			}
		}
		out: []byte
		if mode != .Free {
			m.requests += 1
			if m.requests == m.fail_at {
				return nil, .Out_Of_Memory
			}
			fresh, err := m.inner.procedure(m.inner.data, .Alloc, size, alignment, nil, 0, loc)
			if err != nil {
				return nil, err
			}
			out = fresh
			if out != nil {
				m.live[raw_data(out)] = size
			}
			if old_memory != nil {
				kept := min(old_size, size)
				mem.copy(raw_data(out), old_memory, kept)
				m.copied += kept
			}
		}
		if old_memory != nil {
			delete_key(&m.live, old_memory)
			_, ferr := m.inner.procedure(m.inner.data, .Free, 0, 0, old_memory, old_size, loc)
			if ferr != nil {
				return nil, ferr
			}
		}
		return out, nil
	}
	return m.inner.procedure(m.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

// One job over `n` items with every allocation from `a`. False on a refusal; it
// releases everything it took.
@(private = "file")
Job_Run :: proc(n: int, a: mem.Allocator) -> bool

// An array of `n` arrays of one integer: `n` small appends to the child pool.
@(private = "file")
parse_singletons :: proc(n: int, a: mem.Allocator) -> bool {
	text := strings.concatenate({"[", strings.repeat("[7]", n, context.temp_allocator), "]"}, context.temp_allocator)
	budget: Budget
	p: Pool
	defer pool_destroy(&p)
	if pool_init(&p, &budget, a) != nil {
		return false
	}
	buf := transmute([]u8)text
	pos := 0
	root, f := parse_value(&p, buf, &pos, 0)
	if f != nil {
		return false
	}
	// Each inner array and the outer one keep their token spans.
	outer := p.nodes[root]
	if int(outer.count) != n || len(p.kids) != 2 * n {
		return false
	}
	last := p.nodes[p.kids[int(outer.first) + n - 1]]
	return last.kind == .Array && string(p.nodes[p.kids[last.first]].src) == "7"
}

// `n` short names and strings appended to one list of decoded bytes.
@(private = "file")
decode_small :: proc(n: int, a: mem.Allocator) -> bool {
	out, err := make([dynamic]u8, 0, 0, a)
	if err != nil {
		return false
	}
	defer delete(out)
	name := "/A#42c"
	text := "(de)"
	for _ in 0 ..< n {
		before := len(out)
		if !key_bytes(transmute([]u8)name, &out) {
			return len(out) != before // a refusal leaves no partial key
		}
		before = len(out)
		if !decode_string(transmute([]u8)text, &out) {
			return len(out) != before
		}
	}
	return len(out) == 5 * n && string(out[len(out) - 5:]) == "ABcde"
}

@(test)
test_small_appends_grow_geometrically :: proc(t: ^testing.T) {
	for run, k in ([]Job_Run{parse_singletons, decode_small}) {
		for n in ([2]int{1000, 2000}) {
			m := Mover{inner = context.allocator}
			m.live = make(map[rawptr]int, context.allocator)
			defer delete(m.live)
			testing.expectf(t, run(n, {procedure = mover_proc, data = &m}), "job %d, %d", k, n)
			// An exact reservation per append would ask more than n times and
			// move more than n * n bytes.
			testing.expectf(t, m.requests <= 60, "job %d, %d: %d requests", k, n, m.requests)
			testing.expectf(t, m.copied <= 400 * n, "job %d, %d: %d bytes moved", k, n, m.copied)
			testing.expect_value(t, m.bad, 0)
			testing.expect_value(t, len(m.live), 0)
		}
	}
}

@(test)
test_every_refused_growth_fails_cleanly :: proc(t: ^testing.T) {
	for run, k in ([]Job_Run{parse_singletons, decode_small}) {
		requests := 0
		for fail_at := 0; fail_at <= requests; fail_at += 1 {
			m := Mover{inner = context.allocator, fail_at = fail_at}
			m.live = make(map[rawptr]int, context.allocator)
			defer delete(m.live)
			done := run(100, {procedure = mover_proc, data = &m})
			if fail_at == 0 {
				requests = m.requests
				testing.expect(t, requests > 0)
			}
			testing.expectf(t, done == (fail_at == 0), "job %d, request %d", k, fail_at)
			testing.expect_value(t, m.bad, 0)
			testing.expectf(t, len(m.live) == 0, "job %d, request %d: %d blocks left", k, fail_at, len(m.live))
		}
	}
}

@(test)
test_reserve_more_fits_exactly_and_doubles_past_it :: proc(t: ^testing.T) {
	m := Mover{inner = context.allocator}
	m.live = make(map[rawptr]int, context.allocator)
	defer delete(m.live)
	list, err := make([dynamic]u32, 3, 8, mem.Allocator{procedure = mover_proc, data = &m})
	testing.expect(t, err == nil)
	defer delete(list)
	asked := m.requests
	testing.expect(t, reserve_more(&list, 5))
	testing.expect_value(t, m.requests, asked)
	testing.expect(t, reserve_more(&list, 6))
	testing.expect_value(t, m.requests, asked + 1)
	testing.expect_value(t, cap(list), 16)
	testing.expect(t, !reserve_more(&list, max(int)))
	testing.expect(t, !reserve_more(&list, -1))
	m.fail_at = m.requests + 1
	testing.expect(t, !reserve_more(&list, 100))
	testing.expect_value(t, cap(list), 16)
	testing.expect_value(t, len(list), 3)
}
