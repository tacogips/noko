package runhost

// Pure plan decisions shared by the durable path and its replay consumer.
// Admission, pin equality, launch material and agent projection each have
// one implementation here. The coordinator and the binding readers call the
// same procedures, so a replay observes the production decision and never a
// copy. Nothing here touches a file, a store or a provider.

import fpl "../flowplan"
import "core:mem"

// Both compiler digests of an admitted source.
Plan_Digests :: struct {
	revision, instance: [32]u8,
	agents:             u32,
}

// Frozen material compared with the admitted pair before any launch.
Plan_Material :: struct {
	source_digest: [32]u8, // SHA-256 of the frozen source as reread
	definition:    [32]u8, // identity.definition of the verified binding
	revision:      [32]u8, // admitted at hydration
	instance:      [32]u8, // admitted at hydration
	has_pin:       bool,
	file_pin:      [32]u8, // pin as reread
	session_pin:   [32]u8, // pin as verified at hydration
}

// A Plan_1 binding commits revision and instance. Both must equal the pair
// admitted from the frozen source. Legacy bindings claim no stored instance.
plan_pin_matches :: proc(info: Binding_Info, pin: Maybe([32]u8), revision, instance: [32]u8) -> bool {
	if info.version != .Plan_1 {
		return true
	}
	stored, has := pin.?
	return has && stored == instance && revision == info.header.identity.definition
}

// Launch preflight on the reread source and pin. A missing pin is only legal
// for a legacy run, which never sets has_pin.
plan_material_ok :: proc(m: Plan_Material) -> bool {
	if m.source_digest != m.definition || m.revision != m.definition {
		return false
	}
	if !m.has_pin {
		return true
	}
	return m.file_pin == m.session_pin && m.file_pin == m.instance
}

@(private)
first_agent_step :: proc(h: ^fpl.Plan) -> (fpl.Step_Index, bool) {
	sum, ok := fpl.summary(h)
	if !ok {
		return 0, false
	}
	for i in 0 ..< sum.steps {
		sv, found := fpl.step(h, fpl.Step_Index(i))
		if !found {
			return 0, false
		}
		if nv, nok := fpl.node(h, sv.node); nok && nv.kind == .Agent {
			return fpl.Step_Index(i), true
		}
	}
	return 0, false
}

// Copies first then second of the exact step projection into stable storage.
// Both lengths are checked against remaining capacity. False means nothing
// may launch.
project_into :: proc(h: ^fpl.Plan, step: fpl.Step_Index, incoming: string, dst: []u8) -> (n: int, ok: bool) {
	proj, d := fpl.project(h, step, incoming)
	if d.code != .None {
		return 0, false
	}
	if len(proj.first) > len(dst) || len(proj.second) > len(dst) - len(proj.first) {
		return 0, false
	}
	n = copy(dst, proj.first)
	n += copy(dst[n:], proj.second)
	return n, true
}

// Runs the create and reopen admission and reports the compiler digests.
// The code is the exact diagnostic text of the real path.
plan_digests :: proc(source: []u8, agent: bool, a: mem.Allocator) -> (d: Plan_Digests, code: string) {
	ad, c := admit_source(source, agent, a)
	if len(c) != 0 {
		return {}, c
	}
	defer admitted_release(&ad)
	d.revision, d.instance = ad.revision, ad.instance
	if sum, ok := fpl.summary(&ad.handle); ok {
		d.agents = sum.agents
	}
	return d, ""
}

// Admits the source as the real path does, then projects the first agent step
// for the incoming bytes into dst. A failed projection returns "projection".
plan_project :: proc(source: []u8, agent: bool, incoming: string, dst: []u8, a: mem.Allocator) -> (n: int, code: string) {
	ad, c := admit_source(source, agent, a)
	if len(c) != 0 {
		return 0, c
	}
	defer admitted_release(&ad)
	step, found := first_agent_step(&ad.handle)
	if !found {
		return 0, "projection"
	}
	ok: bool
	n, ok = project_into(&ad.handle, step, incoming, dst)
	if !ok {
		return 0, "projection"
	}
	return n, ""
}
