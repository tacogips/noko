#+build darwin
package containercli

// The engine and image of one container workflow step
// (docs/migration/noko-container-steps.md sections 4 and 6.2). Only the local
// registry, the host configuration and the environment are read. Nothing is
// started.

import "base:runtime"
import "core:mem"
import "core:strings"
import reg "../containerregistry"
import store "../containerregistry/store"

// Each member is empty when the plan does not give it. The plan compiler admits
// only: nothing, profile, profile with image, or runtime with image.
Step_Select :: struct {profile, runtime, image: string}

Step_Reason :: enum u8 {
	None, No_Default, Profile_Unavailable, Invalid_Config, Registry_Unreadable,
	Podman_Unsupported, Apple_Unsupported, Endpoint_Refused, Runner_Missing, Out_Of_Memory,
}

// Both strings are allocated from the caller's allocator.
Step_Target :: struct {runner, image: string}

@(private)
STEP_ENDPOINT_BYTES :: 1024

step_target_destroy :: proc(t: ^Step_Target, a: mem.Allocator) {
	delete(t.runner, a)
	delete(t.image, a)
	t^ = {}
}

// The local Docker endpoint of this process. The result is allocated from a.
step_endpoint :: proc(a: mem.Allocator) -> (endpoint: string, reason: Step_Reason) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = a == context.temp_allocator)
	found, present, message := engine_endpoint(.Docker)
	if message != "" || !present || len(found) > STEP_ENDPOINT_BYTES {return "", .Endpoint_Refused}
	owned, err := strings.clone(found, a)
	if err != nil {return "", .Out_Of_Memory}
	return owned, .None
}

@(private)
step_overrides :: proc(root: string) -> (out: reg.Overrides, reason: Step_Reason) {
	data, missing, err := store.read_root_file(root, "config.toml", CONFIG_BYTES, context.temp_allocator)
	if err == .Out_Of_Memory {return {}, .Out_Of_Memory}
	if err != .None {return {}, .Invalid_Config}
	if missing {return {}, .None}
	parsed, ok := parse_overrides(string(data))
	if !ok {return {}, .Invalid_Config}
	return parsed, .None
}

@(private)
step_reason_of :: proc(decision: reg.Resolution) -> Step_Reason {
	#partial switch decision {
	case .Ok: return .None
	case .No_Default: return .No_Default
	case .Profile_Unavailable: return .Profile_Unavailable
	case .Apple_Not_Admitted: return .Apple_Unsupported
	}
	return .Invalid_Config
}

// The registry's selection. The result borrows temporary memory.
@(private)
step_registered :: proc(want: Step_Select) -> (target: reg.Target, reason: Step_Reason) {
	root, rooted := app_root()
	if !rooted {return {}, .Registry_Unreadable}
	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot, context.temp_allocator)
	// The snapshot lives in temporary memory and ends with the caller's guard.
	if err := store.load(root, &snapshot); err != .None {
		return {}, .Out_Of_Memory if err == .Out_Of_Memory else .Registry_Unreadable
	}
	named := want.profile != ""
	overrides: reg.Overrides
	if !named {
		overrides = step_overrides(root) or_return
	}
	decided, decision := reg.resolve(&snapshot, want.profile, named, overrides)
	if decision != .Ok {return {}, step_reason_of(decision)}
	if want.image != "" {decided.image = want.image}
	return decided, .None
}

// Decides the runner and the image of one step. No process is started.
step_target :: proc(want: Step_Select, a: mem.Allocator) -> (target: Step_Target, reason: Step_Reason) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = a == context.temp_allocator)
	decided: reg.Target
	if want.runtime != "" {
		kind, known := reg.runtime_parse(want.runtime)
		if !known || want.image == "" || want.profile != "" {return {}, .Invalid_Config}
		decided = {runtime = kind, image = want.image}
	} else {
		decided = step_registered(want) or_return
	}
	switch decided.runtime {
	case .Podman: return {}, .Podman_Unsupported
	case .Apple_Container: return {}, .Apple_Unsupported
	case .Docker:
	}
	runner := decided.runner_path
	if runner == "" {
		found, ok := find_runner(reg.runtime_name(.Docker))
		if !ok {return {}, .Runner_Missing}
		runner = found
	}
	if !reg.valid_path(runner) || !regular_file(runner, true) {return {}, .Runner_Missing}
	owned_runner, rerr := strings.clone(runner, a)
	if rerr != nil {return {}, .Out_Of_Memory}
	owned_image, ierr := strings.clone(decided.image, a)
	if ierr != nil {
		delete(owned_runner, a)
		return {}, .Out_Of_Memory
	}
	return {owned_runner, owned_image}, .None
}
