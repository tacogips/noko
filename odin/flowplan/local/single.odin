package local

// Execution of exactly one selected step of an immutable plan
// (docs/migration/noko-catalog-single-step.md). The source plan is never
// changed. Only the private mechanical view loses its routes.

import "core:mem"
import fp ".."
import fr "../../flowrun"

@(private)
no_clock :: proc(ctx: rawptr) -> u64 {return 0}

@(private)
selected_preflight :: proc(p: ^fp.Plan, ordinal: fp.Step_Index, caps: fp.Capabilities, cfg: fr.Run_Config, host: fr.Host) -> fp.Diagnostic {
 if d := preflight(p, caps, cfg, host, only = ordinal); d.code != .None {return d}
 st, found := fp.step(p, ordinal)
 if !found {return config_error(.Usage, "step")}
 // A worker or join needs live wave state that a single call cannot supply.
 if st.role != .Ordinary {return {code = .Unsupported, phase = .Graph}}
 return {}
}

// Every refusal of execute_step that needs no driver, with no callback.
check_step :: proc(p: ^fp.Plan, ordinal: fp.Step_Index, caps: fp.Capabilities, cfg: fr.Run_Config) -> fp.Diagnostic {
 return selected_preflight(p, ordinal, caps, cfg, fr.Host{now_ms = no_clock, start = bridge_start, join = bridge_join})
}

// Keep original ordinals and identities. The selected step becomes the entry
// and the only reachable step, with no successor, wave or question.
@(private)
isolate :: proc(v: ^View, ordinal: u32) -> bool {
 p := v.plan
 if int(ordinal) >= p.n_steps {return false}
 row := &p.steps[ordinal]
 id, node := row.id, row.node
 row^ = {}
 row.id, row.node = id, node
 row.role, row.succ = .Ordinary, .Finish
 p.entry = ordinal
 return true
}

execute_step :: proc(p: ^fp.Plan, ordinal: fp.Step_Index, incoming: string, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Driver, observations: ^Observations, a: mem.Allocator) -> (fr.Run_Result, fp.Diagnostic) {
 if observations != nil {observations^ = {}}
 check := fr.Host{now_ms = driver.now_ms}
 if driver.start != nil {check.start = bridge_start}
 if driver.join != nil {check.join = bridge_join}
 if d := selected_preflight(p, ordinal, caps, cfg, check); d.code != .None {return {}, d}
 if !variant_applies(p,driver.variant,ordinal) {return {}, {code=.Usage,phase=.Execution}}
 if a.procedure == nil {return {}, {code = .Out_Of_Memory, phase = .Execution}}
 // The window form only lowers tagged rows that isolation makes unreachable.
 v, code := make_view(p, a, true)
 if code != .None {return {}, {code = code, phase = .Execution}}
 defer release_view(&v)
 if !isolate(&v, u32(ordinal)) {return {}, {code = .Internal, phase = .Execution}}
 b, err := new(Bridge, a)
 if err != nil {return {}, {code = .Out_Of_Memory, phase = .Execution}}
 defer {mem.zero_explicit(b, size_of(Bridge)); free(b, a)}
 b.plan, b.driver, b.observations = p, driver, observations
 host := fr.Host{ctx = b, now_ms = bridge_now, start = bridge_start, join = bridge_join}
 if driver.wait != nil {host.wait = bridge_wait}
 if driver.cancelled != nil {host.cancelled = bridge_cancelled}
 effective := cfg
 effective.max_steps = 1
 v.plan.admitted = true
 return fr.run_seeded(v.plan, incoming, effective, host, a), {}
}
