package launchvalues

// Zero is absent for positive controls. The boolean uses explicit presence.
Options :: struct {
	entry: string,
	variables, patches: Value,
	concurrency, max_steps, loop_iterations: u32,
	disable_guard: Maybe(bool),
	step_timeout_ms, deadline_ms: u64,
}

// Budget arithmetic is checked before adding. A supplied loop allowance
// counts extra issues beyond one pass through the authored step table.
step_limit :: proc(
	steps, authored, host, explicit, loop: u32,
	disable: bool,
) -> (u32, bool) {
	if steps == 0 || authored == 0 || host == 0 || explicit > host || loop > host {
		return 0, false
	}
	if disable && (explicit != 0 || loop != 0) {return 0, false}
	limit := host
	if explicit != 0 {
		limit = explicit
	} else if loop != 0 {
		if loop > max(u32) - steps {return 0, false}
		limit = steps + loop
	} else if disable {
		limit = min(host, 1_000_000)
	}
	return min(limit, authored, host), true
}

// Structural validation is available to both adapters. The compiler checks
// the node kind and the authorized route, access level and settings.
patch_shape :: proc(patches: Value) -> bool {
	if kind(patches) != .Object {return false}
	cursor: u32
	for {
		_, patch, more := next(patches, &cursor)
		if !more {return true}
		if kind(patch) != .Object {return false}
		inner: u32
		for {
			field, value, present := next(patch, &inner)
			if !present {break}
			if kind(value) != .Text || text(value) == "" {return false}
			switch field {
			case "agentSandbox":
				level := text(value)
				if level != "read-only" && level != "workspace-write" && level != "danger-full-access" {return false}
			case "executionBackend", "model", "effort":
			case: return false
			}
		}
	}
}
