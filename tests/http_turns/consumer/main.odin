// An external, offline consumer of the public httpturns operations. Every
// denied turn must return before any clock read, revocation poll, credential
// use or dial. Prints one line per case for check.py.
package main

import "core:fmt"
import "core:os"
import adapter "../../../odin/adapter"
import httpturns "../../../odin/httpturns"

Probe :: struct {
	clock_reads, revoke_polls: int,
}

clock_probe :: proc(ctx: rawptr) -> u64 {
	(^Probe)(ctx).clock_reads += 1
	return 1
}

revoke_probe :: proc(ctx: rawptr) -> bool {
	(^Probe)(ctx).revoke_polls += 1
	return false
}

Case :: struct {
	label: string,
	in_:   httpturns.Run_Input,
}

main :: proc() {
	if len(os.args) == 7 {
		run_typed_consumer(os.args[1], os.args[2], os.args[3], os.args[4], os.args[5], os.args[6])
		return
	}
	routes := [?]adapter.Route{.Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter}
	for route in routes {
		row, known := httpturns.endpoint_of(route)
		assert(known)
		name := adapter.http_provider_name(route)
		model := "m1"
		probe: Probe
		base := httpturns.Run_Input {
			route    = route,
			identity = {"run-1", "step", "node", 1},
			provider = name,
			model    = model,
			endpoint = row.public_base,
			grant    = {name, model, row.public_base},
			mode     = .Public,
			prompt   = "hello",
			revoke   = {&probe, revoke_probe},
			limits   = {absolute_deadline_ms = 10, clock = {&probe, clock_probe}},
		}
		cases := [5]Case{{"public", base}, {"provider", base}, {"model", base}, {"endpoint", base}, {"loopback_on_public_base", base}}
		cases[1].in_.grant.provider = "other"
		cases[2].in_.grant.model = "m2"
		cases[3].in_.grant.endpoint = "https://example.invalid/v1"
		cases[4].in_.mode = .Loopback
		for c in cases {
			out, facts := httpturns.run(c.in_, {}, {}, context.allocator)
			fmt.println(route, c.label, out.reason, facts.counts, probe.clock_reads, probe.revoke_polls)
			adapter.free_step_outcome(&out, context.allocator)
		}
	}
}
