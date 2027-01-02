package main

// The driver supplies only action operands, after validating the reviewed ITF
// export. Every stdout row is an observation of the production guard.
import "core:encoding/json"
import "core:fmt"
import "core:os"
import lw "noko:localweb"

decode_input :: proc(value: json.Value) -> (Input, bool) {
	fields, object_ok := value.(json.Object)
	if !object_ok || len(fields) != 3 {return {}, false}
	op, op_ok := fields["op"].(json.String)
	arg, arg_ok := fields["arg"].(json.String)
	host, host_ok := fields["host"].(json.String)
	return {op, arg, host}, op_ok && arg_ok && host_ok
}

record_row :: proc(trace_index, row_index: int, before, after: lw.Account_Guard, input: Input, outcome: lw.Account_Result) {
	prior_record := lw.Account_Record.absent
	if input.op == "publish" || input.op == "unpublish" {prior_record = before.record}
	fmt.printfln("%d\t%d\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%v\t%d",
		trace_index, row_index, after.phase, after.origin, after.mixed, after.listener,
		after.control, after.record, after.pins, after.lost, after.failed, after.slot,
		after.result, after.effect, before.lost, prior_record, outcome, after.port)
}

replay_trace :: proc(trace: json.Value, trace_index: int) -> bool {
	rows, array_ok := trace.(json.Array)
	if !array_ok || len(rows) == 0 {return false}
	guard: lw.Account_Guard
	for row, row_index in rows {
		input, decoded := decode_input(row)
		if !decoded {return false}
		before := guard
		outcome: lw.Account_Result
		if row_index == 0 {
			if input != (Input{"init", "none", "none"}) {return false}
			guard = lw.account_init()
			outcome = guard.result
		} else {
			variable_ok: bool
			outcome, variable_ok = apply(&guard, input)
			if !variable_ok {
				fmt.eprintfln("unknown replay operand at trace %d row %d", trace_index, row_index)
				return false
			}
		}
		record_row(trace_index, row_index, before, guard, input, outcome)
	}
	return true
}

replay_batch :: proc(path: string) -> bool {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {return false}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {return false}
	defer json.destroy_value(value)
	traces, array_ok := value.(json.Array)
	if !array_ok || len(traces) == 0 {return false}
	for trace, index in traces {
		if !replay_trace(trace, index) {
			fmt.eprintfln("invalid trace %d", index)
			return false
		}
	}
	return true
}

main :: proc() {
	if len(os.args) != 2 || !replay_batch(os.args[1]) {
		fmt.eprintln("expected a batch of account replay inputs")
		os.exit(2)
	}
}
