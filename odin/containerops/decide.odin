// Package containerops holds the pure decisions of `noko storage container` and
// `noko setup container`. It performs no IO and starts no process. The Darwin
// host and the Quint replay share these procedures.
// See docs/migration/noko-legacy-container-ops.md.
package containerops

import "core:strings"

MIB :: 1024 * 1024

// Ordered so that the larger value is the worse one. Low is never downgraded.
Status :: enum u8 {
	Ok,
	Unknown,
	Low,
}

Engine :: enum u8 {
	None,
	Apple_Not_Admitted,
	// A configured Docker or Podman target without a usable runner or local endpoint.
	Unreachable,
	Admitted,
}

Probe :: enum u8 {
	Not_Run,
	Supported,
	Unsupported,
}

Reclaim_Decision :: enum u8 {
	Skip_Read_Only,
	Unavailable,
	Skip_No_Budget,
	// Every other precondition holds and the help probe must run next.
	Probe,
	Unsupported,
	Prune,
}

status_name :: proc(status: Status) -> string {
	switch status {
	case .Ok: return "ok"
	case .Unknown: return "unknown"
	case .Low: return "low"
	}
	return "unknown"
}

worst :: proc(a, b: Status) -> Status {
	return a if a > b else b
}

volume_status :: proc(available_bytes: u64, minimum_free_mib: Maybe(u64)) -> Status {
	minimum, present := minimum_free_mib.?
	if present && u128(available_bytes) < u128(minimum) * MIB {
		return .Low
	}
	return .Ok
}

effective_budget :: proc(cli_keep, policy_budget: Maybe(u64)) -> Maybe(u64) {
	if _, present := cli_keep.?; present {return cli_keep}
	return policy_budget
}

decide_reclaim :: proc(requested: bool, engine: Engine, budget: Maybe(u64), probe: Probe) -> Reclaim_Decision {
	if !requested {return .Skip_Read_Only}
	if engine != .Admitted {return .Unavailable}
	if _, present := budget.?; !present {return .Skip_No_Budget}
	if probe == .Unsupported {return .Unsupported}
	return .Probe if probe == .Not_Run else .Prune
}

// The diagnostic of a requested reclaim that runs no prune.
reclaim_diagnostic :: proc(decision: Reclaim_Decision) -> string {
	switch decision {
	case .Unavailable: return "reclaim target unavailable"
	case .Skip_No_Budget: return "reclaim skipped: set --keep-storage-mib, [container_storage] build_cache_budget_mib, or NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB"
	case .Unsupported: return "reclaim is unsupported for this runtime"
	case .Skip_Read_Only, .Probe, .Prune: return ""
	}
	return ""
}

help_advertises_keep_storage :: proc(help: string) -> bool {
	return strings.contains(help, "--keep-storage")
}

exit_code :: proc(status: Status, reclaim_requested, reclaim_succeeded: bool) -> int {
	if status == .Low {return 3}
	if reclaim_requested && !reclaim_succeeded {return 1}
	return 0
}
