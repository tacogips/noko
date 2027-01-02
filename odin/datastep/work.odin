package datastep

import "core:mem"

// One evaluation: a private arena, the work and node budgets, and the stop poll.
// A Work must not be copied or moved: its allocator points at its own arena.
@(private)
Work :: struct {
	arena:                mem.Dynamic_Arena,
	a:                    mem.Allocator, // lifetime: the arena field above
	stop:                 Stop,
	limits:               Limits,
	ticks, nodes, polled: int,
	exhausted: bool,
}

@(private)
work_begin :: proc(w: ^Work, backing: mem.Allocator, stop: Stop, limits: Limits) {
	mem.dynamic_arena_init(&w.arena, backing, backing)
	w.a = mem.dynamic_arena_allocator(&w.arena)
	w.stop, w.limits = stop, limits
	w.ticks, w.nodes, w.polled = 0, 0, 0
	w.exhausted = false
}

// Releases every value of the evaluation. Nothing returned to a caller may
// point into the arena.
@(private)
work_end :: proc(w: ^Work) {
	mem.dynamic_arena_destroy(&w.arena)
	w.a = {}
}

@(private)
stopped :: proc(w: ^Work) -> bool {
	return w.stop.check != nil && w.stop.check(w.stop.ctx)
}

// One tick per visited value or compared member. The stop is polled every 1024 ticks.
@(private)
tick :: proc(w: ^Work, n: int = 1) -> Reason {
	if n > w.limits.work-w.ticks {w.exhausted = true; return .Limit}
	w.ticks += n
	w.polled += n
	if w.polled >= 1024 {
		w.polled = 0
		if stopped(w) {return .Cancelled}
	}
	return .None
}

// Ticks for bytes compared, normalized, hashed or encoded.
@(private)
tick_bytes :: proc(w: ^Work, n: int) -> Reason {
	return tick(w, 1 + n/64)
}
