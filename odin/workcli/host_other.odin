#+build !darwin
package workcli

// Without verified private-descriptor storage the work operator fails closed:
// help and usage still work, every data action reports unsupported.

import wb "../workboard"
import wp "../workplan"
import wv "../workview"

host_prepare :: proc() {}

host_write :: proc(fd: i32, data: string) -> bool {
	return false
}

run_store :: proc(p: ^Parsed, cap: wp.Capability, rep: ^Report, out: ^Buffer) -> int {
	rep.outcome, rep.reason = .Unsupported, "unsupported"
	render(rep, p.json, out)
	return exit_code(rep.outcome)
}

@(private)
run_public :: proc(p: ^Parsed, out: ^Buffer) -> (code: int, to_err: bool) {
	put(out, "board store is unsupported\n")
	return 1, true
}

run_deliverable :: proc(p: ^Deliverable_Parsed, rep: ^Deliverable_Report, out: ^Buffer) -> int {
	rep.outcome, rep.reason = .Unsupported, "unsupported"
	render_deliverable(rep, p.json, out)
	return exit_code(rep.outcome)
}

List_Consumer :: #type proc(ctx: rawptr, view: ^wv.View, version: u64) -> bool

// Without verified private-descriptor storage no list read is possible.
read_list :: proc(root: string, topic: wb.Topic_ID, ctx: rawptr, consume: List_Consumer) -> bool {
	return false
}

Guard :: struct {
	present: bool,
	version: u64,
}

read_show :: proc(root: string, topic: wb.Topic_ID, task: wb.Task_ID, guard: Guard, ctx: rawptr, consume: List_Consumer) -> bool {
	return false
}

read_lanes :: proc(root: string, topic: wb.Topic_ID, guard: Guard, ctx: rawptr, consume: List_Consumer) -> bool {
	return false
}
