package containerops

import reg "../containerregistry"
import "core:mem"
import "core:strings"

Capacity :: struct {
	path:            string,
	available_bytes: u64,
}

// The report owns its capacity paths, diagnostics and usage text.
Report :: struct {
	status:      Status,
	runtime:     Maybe(reg.Runtime),
	policy:      Policy,
	capacity:    [dynamic]Capacity,
	// Canonical JSON. Empty means absent, as does an empty builder.
	usage:       string,
	builder:     string,
	reclaim:     Maybe(bool),
	diagnostics: [dynamic]string,
	allocator:   mem.Allocator,
}

report_init :: proc(r: ^Report, policy: Policy, allocator := context.allocator) {
	r^ = {policy = policy, allocator = allocator}
	r.capacity.allocator = allocator
	r.diagnostics.allocator = allocator
}

report_destroy :: proc(r: ^Report) {
	for c in r.capacity {delete(c.path, r.allocator)}
	for d in r.diagnostics {delete(d, r.allocator)}
	delete(r.capacity)
	delete(r.diagnostics)
	delete(r.usage, r.allocator)
	r^ = {}
}

add_diagnostic :: proc(r: ^Report, parts: ..string) {
	append(&r.diagnostics, strings.concatenate(parts, r.allocator))
}

observe_volume :: proc(r: ^Report, path: string, available_bytes: u64) {
	r.status = worst(r.status, volume_status(available_bytes, r.policy.minimum_free_mib))
	append(&r.capacity, Capacity{strings.clone(path, r.allocator), available_bytes})
}

observe_failure :: proc(r: ^Report, reason: string, after_reclaim: bool) {
	r.status = worst(r.status, .Unknown)
	add_diagnostic(r, "capacity unavailable after reclaim: " if after_reclaim else "capacity unavailable: ", reason)
}

observe_no_engine_volume :: proc(r: ^Report, reason: string) {
	r.status = worst(r.status, .Unknown)
	add_diagnostic(r, "container data volume unavailable: ", reason)
}

// Forget the measurements taken before a prune.
begin_recheck :: proc(r: ^Report) {
	for c in r.capacity {delete(c.path, r.allocator)}
	clear(&r.capacity)
	r.status = .Ok
}

@(private)
write_member :: proc(b: ^strings.Builder, name: string, value: u64) {
	strings.write_string(b, name)
	strings.write_u64(b, value)
}

// One compact newline-terminated object with sorted keys. The caller owns it.
render_json :: proc(r: ^Report, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '{')
	if r.builder != "" {
		strings.write_string(&b, `"builder":`)
		write_json_string(&b, r.builder)
		strings.write_byte(&b, ',')
	}
	strings.write_string(&b, `"capacity":[`)
	for c, i in r.capacity {
		if i > 0 {strings.write_byte(&b, ',')}
		write_member(&b, `{"availableBytes":`, c.available_bytes)
		strings.write_string(&b, `,"path":`)
		write_json_string(&b, c.path)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"diagnostics":[`)
	for d, i in r.diagnostics {
		if i > 0 {strings.write_byte(&b, ',')}
		write_json_string(&b, d)
	}
	strings.write_string(&b, `],"policy":{`)
	if budget, ok := r.policy.build_cache_budget_mib.?; ok {
		write_member(&b, `"buildCacheBudgetMiB":`, budget)
		strings.write_byte(&b, ',')
	}
	write_member(&b, `"commandTimeoutSeconds":`, r.policy.command_timeout_seconds)
	if minimum, ok := r.policy.minimum_free_mib.?; ok {
		write_member(&b, `,"minimumFreeMiB":`, minimum)
	}
	strings.write_byte(&b, '}')
	if success, ok := r.reclaim.?; ok {
		strings.write_string(&b, `,"reclaim":`)
		strings.write_string(&b, reclaim_json(success))
	}
	if runtime, ok := r.runtime.?; ok {
		strings.write_string(&b, `,"runtime":`)
		write_json_string(&b, reg.runtime_name(runtime))
	}
	strings.write_string(&b, `,"status":`)
	write_json_string(&b, status_name(r.status))
	if r.usage != "" {
		strings.write_string(&b, `,"usage":`)
		strings.write_string(&b, r.usage)
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private)
reclaim_json :: proc(success: bool) -> string {
	return `{"success":true}` if success else `{"success":false}`
}

// The historical text layout with a final newline. The caller owns it.
render_text :: proc(r: ^Report, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Container storage: ")
	strings.write_string(&b, status_name(r.status))
	if runtime, ok := r.runtime.?; ok {
		strings.write_string(&b, "\nRuntime: ")
		strings.write_string(&b, reg.runtime_name(runtime))
	}
	if minimum, ok := r.policy.minimum_free_mib.?; ok {
		write_member(&b, "\nMinimum free: ", minimum)
		strings.write_string(&b, " MiB")
	}
	if budget, ok := r.policy.build_cache_budget_mib.?; ok {
		write_member(&b, "\nBuild cache budget: ", budget)
		strings.write_string(&b, " MiB")
	}
	write_member(&b, "\nCommand timeout: ", r.policy.command_timeout_seconds)
	strings.write_string(&b, " seconds")
	for c in r.capacity {
		strings.write_byte(&b, '\n')
		strings.write_string(&b, c.path)
		write_member(&b, ": ", c.available_bytes)
		strings.write_string(&b, " bytes available")
	}
	if r.builder != "" {
		strings.write_string(&b, "\nBuilder: ")
		strings.write_string(&b, r.builder)
	}
	if r.usage != "" {
		strings.write_string(&b, "\nRuntime usage: ")
		strings.write_string(&b, r.usage)
	}
	if success, ok := r.reclaim.?; ok {
		strings.write_string(&b, "\nReclaim: ")
		strings.write_string(&b, reclaim_json(success))
	}
	for d in r.diagnostics {
		strings.write_byte(&b, '\n')
		strings.write_string(&b, d)
	}
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}
