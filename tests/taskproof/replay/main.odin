#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "accounting"
import "authority"
import "history"
import "interrupt"
import q "../../../vendor/raven/quint-odin"

PRODUCER_SEED :: 12345
RANDOM_TRACES :: 1000
MAX_ROWS :: 61 // init plus the 60 simulation steps

Model :: enum { History, Interrupt, Authority }

main :: proc() {
	os.exit(run_cli(os.args[1:]))
}

run_cli :: proc(args: []string) -> int {
	if len(args) == 2 && args[0] == "vectors" {
		return accounting.run(args[1], context.allocator)
	}
	if len(args) >= 2 {
		for model in Model {
			if args[1] != model_name(model) do continue
			if len(args) == 4 && args[0] == "traces" {
				return run_corpus(model, args[2], args[3])
			}
			if len(args) == 3 && args[0] == "one" {
				return run_one(model, args[2])
			}
		}
	}
	fmt.eprintln("usage: replay vectors FILE | traces {History|Interrupt|Authority} DIRECTED_DIR RANDOM_DIR | one MODEL FILE")
	return 2
}

model_name :: proc(model: Model) -> string {
	names := [Model]string{.History = "History", .Interrupt = "Interrupt", .Authority = "Authority"}
	return names[model]
}

Product :: struct {
	path: string,
	data: []byte,
	rows: int,
}

run_one :: proc(model: Model, path: string) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	data, reason := read_product(nil, path, a)
	if reason != "" {
		invalid({model, path, -1}, "file", reason)
		return 2
	}
	rows, ok := preflight(model, path, data, 0)
	if !ok do return 2
	if status := replay_product(model, {path, data, rows}); status != 0 do return status
	fmt.printfln("taskproof %s one path=%q rows=%d", model_name(model), path, rows)
	return 0
}

run_corpus :: proc(model: Model, directed_dir, random_dir: string) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// Keep the exact preflighted bytes. A later fixture never reopens an input.
	directed, directed_ok := load_stream(model, directed_dir, .Directed, a)
	if !directed_ok do return 2
	random, random_ok := load_stream(model, random_dir, .Random, a)
	if !random_ok do return 2
	for stream in ([2]Stream{.Directed, .Random}) {
		products := directed if stream == .Directed else random
		rows := 0
		for product in products {
			if status := replay_product(model, product); status != 0 do return status
			rows += product.rows
		}
		fmt.printfln("taskproof %s %s expected_seed=%d traces=%d rows=%d",
			model_name(model), "directed" if stream == .Directed else "random", PRODUCER_SEED, len(products), rows)
	}
	return 0
}

replay_product :: proc(model: Model, product: Product) -> int {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	trace: q.Trace
	if err := q.parse_trace(&trace, product.data, context.allocator); err != nil {
		invalid({model, product.path, -1}, "ITF", q.error_string(err))
		return 2
	}
	defer q.destroy_trace(&trace)
	// The consumers borrow the trace through this call and report the first
	// differing row and field. Add corpus context without changing that report.
	ok: bool
	switch model {
	case .History: ok = history.check_trace(product.path, &trace, context.allocator)
	case .Interrupt: ok = interrupt.check_trace(product.path, &trace, context.allocator)
	case .Authority: ok = authority.check_trace(product.path, &trace, context.allocator)
	}
	if !ok {
		fmt.eprintfln("taskproof %s path=%q expected_seed=%d replay failed", model_name(model), product.path, PRODUCER_SEED)
		return 1
	}
	return 0
}
