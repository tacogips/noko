package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"

Stream :: enum { Directed, Random }
Witness :: struct { name: string, rows: int }

// The reviewed producer assigns the sequence in declaration order. Pin the
// full name and length so a missing, extra or truncated witness cannot pass.
HISTORY_DIRECTED := [?]Witness{
	{"first_run", 7},
	{"prior_run", 4},
	{"solo_run", 6},
	{"solo_budget_run", 5},
	{"single_run", 5},
	{"round_run", 6},
	{"different_run", 5},
	{"reset_run", 6},
	{"unknown_run", 6},
	{"order_run", 7},
	{"reverse_run", 7},
	{"repeat_run", 6},
	{"stale_run", 5},
	{"duplicate_run", 4},
	{"missing_prior_run", 3},
	{"corruption_run", 4},
	{"human_run", 5},
	{"rollback_run", 8},
	{"scalar_attempt_run", 9},
	{"scalar_token_run", 9},
	{"scalar_wall_run", 9},
	{"scalar_proposal_run", 9},
	{"scalar_visits_run", 9},
	{"scalar_rounds_run", 9},
	{"scalar_stall_run", 9},
	{"scalar_monitor_edges_run", 4},
	{"proposal_partition_run", 4},
	{"token_sources_run", 5},
	{"scalar_overflow_run", 2},
	{"scalar_lower_bound_run", 2},
	{"scalar_monitor_run", 2},
	{"binding_run", 2},
	{"duplicate_cost_run", 2},
}

INTERRUPT_DIRECTED := [?]Witness{
	{"last_run", 5},
	{"last_reverse_run", 5},
	{"idle_run", 6},
	{"lease_equality_run", 4},
	{"progress_run", 7},
	{"wall_regresses_run", 7},
	{"tick_regresses_run", 7},
	{"nested_run", 6},
	{"late_run", 18},
	{"overtaken_run", 7},
	{"action_run", 7},
	{"warn_run", 10},
	{"idle_fail_false_run", 7},
	{"idle_fail_true_run", 7},
	{"idle_warn_false_run", 6},
	{"idle_warn_true_run", 6},
	{"idle_askdirector_false_run", 7},
	{"idle_askdirector_true_run", 7},
	{"hard_fail_false_run", 7},
	{"hard_fail_true_run", 7},
	{"hard_warn_false_run", 7},
	{"hard_warn_true_run", 7},
	{"hard_askdirector_false_run", 7},
	{"hard_askdirector_true_run", 7},
	{"report_run", 7},
	{"checkpoint_before_delivery_run", 8},
	{"stop_before_delivery_run", 6},
	{"report_before_stop_run", 7},
	{"cut_run", 10},
	{"cancel_run", 9},
	{"cancel_before_stop_run", 8},
	{"loss_before_progress_run", 7},
	{"warn_progress_run", 6},
	{"owner_loss_run", 11},
}

AUTHORITY_DIRECTED := [?]Witness{
	{"recovery_run", 11},
	{"invalid_pending_run", 4},
	{"gate_run", 5},
	{"bindings_run", 36},
	{"commit_time_run", 16},
	{"commit_last_run", 4},
	{"pure_authority_run", 5},
	{"close_gate_run", 5},
	{"prompt_time_run", 8},
	{"elapsed_gate_run", 7},
	{"transfer_run", 8},
	{"transfer_reverse_run", 6},
	{"retry_run", 7},
	{"uncertain_run", 9},
	{"uncertain_empty_run", 6},
	{"bounds_run", 9},
	{"cursor_run", 16},
	{"delivered_reopen_run", 8},
	{"publishing_reopen_run", 10},
	{"lost_ack_run", 10},
	{"live_sink_run", 7},
	{"cross_run", 4},
	{"cross_reverse_run", 4},
	{"stale_decision_run", 6},
	{"root_run", 17},
}

witnesses :: proc(model: Model) -> []Witness {
	switch model {
	case .History: return HISTORY_DIRECTED[:]
	case .Interrupt: return INTERRUPT_DIRECTED[:]
	case .Authority: return AUTHORITY_DIRECTED[:]
	}
	return nil
}

Entry :: struct {
	name: string,
	rows: int,
	found: bool,
}

stream_entries :: proc(model: Model, stream: Stream, a: mem.Allocator) -> (entries: []Entry, ok: bool) {
	directed := witnesses(model)
	count := len(directed) if stream == .Directed else RANDOM_TRACES
	result, alloc := make([]Entry, count, a)
	if alloc != nil do return nil, false
	for &entry, index in result {
		sequence := fmt.tprintf("%d", index)
		name: string
		if stream == .Directed {
			name, alloc = strings.concatenate({directed[index].name, "-", sequence, ".itf.json"}, a)
			entry.rows = directed[index].rows
		} else {
			name, alloc = strings.concatenate({"run-", sequence, ".itf.json"}, a)
			entry.rows = MAX_ROWS
		}
		if alloc != nil do return nil, false
		entry.name = name
	}
	slice.sort_by(result, proc(x, y: Entry) -> bool { return x.name < y.name })
	return result, true
}

load_stream :: proc(model: Model, path: string, kind: Stream, a: mem.Allocator) -> ([]Product, bool) {
	site := Site{model, path, -1}
	entries, entries_ok := stream_entries(model, kind, a)
	if !entries_ok do return nil, invalid(site, "inventory", "cannot allocate inventory")
	if path == "" || strings.index_byte(path, 0) >= 0 do return nil, invalid(site, "inventory", "invalid directory path")
	cpath, allocation := strings.clone_to_cstring(path, a)
	if allocation != nil do return nil, invalid(site, "inventory", "cannot allocate directory path")
	fd := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 do return nil, invalid(site, "inventory", "cannot open directory")
	dir := posix.fdopendir(fd)
	if dir == nil {
		closed := posix.close(fd)
		return nil, invalid(site, "inventory", "cannot read or close directory" if closed != .OK else "cannot read directory")
	}
	// dir owns fd. Reads are anchored to it and the directory is closed before
	// any replay, including on partial inventory or preflight failure.
	products, valid := load_entries(site, dir, entries, a)
	if posix.closedir(dir) != .OK do return nil, invalid(site, "inventory", "cannot close directory")
	return products, valid
}

load_entries :: proc(site: Site, dir: posix.DIR, entries: []Entry, a: mem.Allocator) -> ([]Product, bool) {
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(dir)
		if item == nil {
			if posix.errno() != .NONE do return nil, invalid(site, "inventory", "directory iteration failed")
			break
		}
		name := string(cstring(rawptr(&item.d_name[0])))
		if name == "." || name == ".." do continue
		index := -1
		for entry, i in entries {
			if entry.name == name {index = i; break}
		}
		if index < 0 || entries[index].found {
			return nil, invalid(site, "inventory", fmt.tprintf("unexpected entry %q", name))
		}
		entries[index].found = true
	}
	for entry in entries {
		if !entry.found do return nil, invalid(site, "inventory", fmt.tprintf("missing entry %q", entry.name))
	}

	products, allocation := make([]Product, len(entries), a)
	if allocation != nil do return nil, invalid(site, "inventory", "cannot allocate products")
	fd := posix.dirfd(dir)
	if fd < 0 do return nil, invalid(site, "inventory", "directory descriptor unavailable")
	for entry, index in entries {
		path, path_error := strings.concatenate({site.path, "/", entry.name}, a)
		if path_error != nil do return nil, invalid(site, "inventory", "cannot allocate product path")
		data, reason := read_product(fd, entry.name, a)
		if reason != "" do return nil, invalid({site.model, path, -1}, "file", reason)
		rows, valid := preflight(site.model, path, data, entry.rows)
		if !valid do return nil, false
		products[index] = {path, data, rows}
	}
	return products, true
}

// Bytes belong to the invocation's corpus arena, or to its one-file arena.
read_product :: proc(parent: Maybe(posix.FD), path: string, a: mem.Allocator) -> ([]byte, string) {
	if path == "" || strings.index_byte(path, 0) >= 0 do return nil, "invalid product path"
	name, alloc := strings.clone_to_cstring(path, a)
	if alloc != nil do return nil, "cannot allocate product name"
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	fd := posix.openat(parent.? or_else posix.AT_FDCWD, name, flags)
	if fd < 0 do return nil, "cannot open regular product"
	data, problem := read_product_fd(fd, a)
	if posix.close(fd) != .OK do return nil, "cannot close product"
	return data, problem
}

read_product_fd :: proc(fd: posix.FD, a: mem.Allocator) -> ([]byte, string) {
	stat: posix.stat_t
	if posix.fstat(fd, &stat) != .OK || u32(transmute(posix._mode_t)stat.st_mode) & 0o170000 != 0o100000 {
		return nil, "expected a regular product"
	}
	// The largest reviewed product is well below a MiB. Check before narrowing.
	if stat.st_size <= 0 || stat.st_size > 1024 * 1024 do return nil, "invalid product size"
	data, alloc := make([]byte, int(stat.st_size), a)
	if alloc != nil do return nil, "cannot allocate product bytes"
	for offset := 0; offset < len(data); {
		n := posix.read(fd, raw_data(data[offset:]), c.size_t(int(len(data)) - offset))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return nil, "cannot read complete product"
		offset += int(n)
	}
	tail: byte
	for {
		n := posix.read(fd, &tail, 1)
		if n < 0 && posix.errno() == .EINTR do continue
		if n != 0 do return nil, "product changed or EOF could not be verified"
		return data, ""
	}
}
