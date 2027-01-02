#+build darwin
package main

// `noko events __agent-run`: runs one workflow of one event as a durable catalog
// run. The request arrives on standard input. The verb gives no new right:
// whoever can start it can already run `noko run --authorize-launch`.

import "core:c"
import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import catalog "../../catalog"
import evs "../../eventsserve"
import fp "../../flowplan"
import ph "../../planhost"
import runhost "../../runhost"

// lifetime: on the stack of events_agent_child_main until catalog_main returned.
@(private = "file")
Ees_Child_State :: struct {
	access:   Catalog_Access,
	expected: catalog.Snapshot, // id borrows the request arena
	inputs:   ph.Inputs, // borrows the request inputs, which stay in place
	owner:    catalog.Owner,
	workflow: Ees_Workflow,
	opened:   bool,
}

@(private = "file")
ees_child_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
	st := (^Ees_Child_State)(ctx)
	if st == nil || out == nil || st.opened {
		return .Usage
	}
	owner, failure := ees_catalog_open(st.access)
	if failure != .None {
		return catalog_run_status(failure)
	}
	st.owner = owner
	// The child has no use for the token, so it is temporary.
	load := ees_workflow_load(&st.owner, st.expected.id, st.inputs, &st.workflow, context.temp_allocator)
	status := runhost.Catalog_Status.Ok
	switch load {
	case .Ok:
		if st.workflow.sequence != st.expected.sequence || st.owner.root.authority != st.expected.authority {
			status = .Conflict
		}
	case .Missing:
		status = .Missing
	case .Inactive, .Changed:
		status = .Conflict
	case .Refused:
		status = .Denied
	}
	summary, known := fp.summary(&st.workflow.plan)
	if status == .Ok && !known {
		status = .Corrupt
	}
	if status != .Ok {
		ees_workflow_release(&st.workflow)
		_ = catalog.close(&st.owner)
		return status
	}
	st.opened = true
	out^ = runhost.Catalog_Selected{
		coord = {authority = st.expected.authority, id = st.expected.id, sequence = st.expected.sequence},
		source = st.workflow.bytes,
		revision = summary.revision,
		instance = summary.instance,
	}
	return .Ok
}

@(private = "file")
ees_child_revalidate :: proc(ctx: rawptr) -> runhost.Catalog_Status {
	st := (^Ees_Child_State)(ctx)
	if st == nil || !st.opened {
		return .Usage
	}
	caller := catalog.Caller{principal = "local", read = true}
	detail, failure := catalog.registry_detail(&st.owner, caller, st.expected.id, false, context.allocator)
	if failure != .None {
		return catalog_run_status(failure)
	}
	defer delete(detail.head.id)
	if detail.head.sequence != st.expected.sequence || !detail.head.active {
		return .Conflict
	}
	return .Ok
}

// Reports false when closing failed. A second call changes nothing.
@(private = "file")
ees_child_release :: proc(ctx: rawptr) -> bool {
	st := (^Ees_Child_State)(ctx)
	if st == nil || !st.opened {
		return true
	}
	st.opened = false
	ees_workflow_release(&st.workflow)
	return catalog.close(&st.owner) == .None
}

// The whole of standard input, at most MAX_AGENT_REQUEST_BYTES.
@(private = "file")
ees_child_input :: proc(allocator: mem.Allocator) -> ([]u8, bool) {
	// One spare byte detects an oversized request.
	buf, err := make([]u8, evs.MAX_AGENT_REQUEST_BYTES + 1, allocator)
	if err != nil {
		return nil, false
	}
	done := 0
	for done < len(buf) {
		remaining: int = len(buf) - done // positive by the loop condition
		n := posix.read(posix.FD(0), raw_data(buf[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n < 0 {
			return nil, false
		}
		if n == 0 {
			return buf[:done], true
		}
		done += int(n)
	}
	return nil, false
}

events_agent_child_main :: proc() -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return 1
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	data, read := ees_child_input(allocator)
	if !read {
		return 2
	}
	request, parsed := evs.parse_agent_request(data, allocator)
	if !parsed {
		return 2
	}
	digits: [24]u8
	steps: [24]u8
	deadline: [24]u8
	// The same argument grammar as a catalog start from the command line, so
	// there is one set of rules for a grant.
	tail := [?]string{
		"--store", request.store,
		"--run-id", ees_decimal(request.run_id, &digits),
		"--catalog-snapshot", request.snapshot,
		"--max-steps", ees_decimal(u64(request.max_steps), &steps),
		"--deadline-ms", ees_decimal(request.deadline_ms, &deadline),
		"--authorize-launch",
		"--claude", request.claude,
		"--workdir", request.workdir,
		"--home", request.home,
		"--model", request.model,
	}
	req, kind := runhost.parse_request("run", tail[:])
	if kind != .Ok || !req.has_snapshot {
		return 2
	}
	for pair in request.inputs {
		if ph.input_add_binding(&req.inputs, pair.name, pair.value) != .None {
			return 2
		}
	}
	access, found := catalog_cli_root(.Read, "noko: events: ")
	if found != .Ready {
		return 1
	}
	defer catalog_close_root(access.root)
	if !catalog_run_roots_apart(access.root, req.root) {
		_ = ees_write(.Err, "noko: events: store root overlaps the catalog or is unavailable\n")
		return 1
	}
	state := Ees_Child_State{
		access = access,
		expected = {authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
		inputs = ph.input_view(&req.inputs),
	}
	host := runhost.Catalog_Host{ctx = &state, begin = ees_child_begin, revalidate = ees_child_revalidate, release = ees_child_release}
	code := runhost.catalog_main(req, &host)
	// The host releases after publication. An early return leaves it here.
	if state.opened && !ees_child_release(&state) && code == 0 {
		code = 1
	}
	return code
}

@(private = "file")
ees_decimal :: proc(value: u64, buf: ^[24]u8) -> string {
	i := len(buf)
	x := value
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return string(buf[i:])
}
